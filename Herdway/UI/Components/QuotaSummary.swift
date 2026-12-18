import SwiftUI

extension QuotaReading {
    /// Fill tint for bars, rings, and borders (`Color.accentColor` for solid cobalt fills).
    var tint: Color {
        guard remaining != nil, isFresh else { return .secondary }
        if window.spendControlReached == true || window.severity >= .high { return .critical }
        if window.severity == .medium { return .caution }
        return .accentColor
    }

    /// AA+/AAA text-safe tint resolving `.accentColor` to `HerdwayTheme.accentText` on dark surfaces.
    var inkTint: Color {
        tint == .accentColor ? HerdwayTheme.accentText : tint
    }
}

/// Elevated lead quota instrument card for the Menu Bar popover: hero tabular `% left`, right-aligned reset timer,
/// calibrated horizontal bar with vertical Braun even-pace vernier tick, and concise verdict line.
struct MenuBarLeadQuotaCard: View {
    let reading: QuotaReading
    var refill: QuotaRefill? = nil
    let openDetails: () -> Void

    var body: some View {
        let runway = QuotaRunway(reading)
        let activeRefill = runway.isOld ? nil : refill
        let heroInk: Color = runway.isOld ? .secondary : (reading.tint == .accentColor ? .primary : reading.inkTint)
        Button(action: openDetails) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(reading.window.agent.shortName) \(reading.window.label)")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let scope = reading.scopeDetail, reading.window.scopeLabel != nil {
                        Text("· \(scope)").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if runway.isOld {
                        Image(systemName: "clock").font(.caption2).foregroundStyle(.secondary)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(runway.remaining == nil ? "—"
                         : runway.isOld ? "\(reading.percentLabel) \(runway.ageClause ?? "cached")"
                         : "\(reading.percentLabel) left")
                        .font(.system(size: 24, weight: .semibold).monospacedDigit())
                        .tracking(-0.5)
                        .foregroundStyle(heroInk)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let reset = runway.resetClause {
                        Text(reset.prefix(1).uppercased() + reset.dropFirst())
                            .font(.herdwayMono)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if !runway.isOld && runway.remaining != nil {
                    RunwayBar(runway: runway, tint: reading.tint, height: 6, calibrated: false)
                }

                if let activeRefill {
                    Label(activeRefill.sentence, systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.positive)
                } else if let line = runway.paceLine {
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(runway.tone == .calm ? Color.secondary : runway.tone.color)
                        .fixedSize(horizontal: false, vertical: true)
                } else if runway.isOld, let age = runway.ageClause {
                    Text("Last reading \(age) · from \(reading.window.agent.displayName)")
                        .font(.caption2).foregroundStyle(.tertiary)
                } else if reading.hasReset {
                    Text(reading.resetLabel).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuBarCardButtonStyle(tint: reading.tint, radius: 10))
        .help(reading.help)
        .accessibilityLabel("\(reading.window.agent.displayName) \(reading.window.label): \(activeRefill?.sentence ?? runway.sentence)")
        .accessibilityHint("Opens quota details")
    }
}

/// Tight hairline-separated secondary quota row inside the Menu Bar popover: window name left,
/// tabular mono `% · reset` right, slim `4pt` bar underneath.
struct MenuBarSecondaryQuotaRow: View {
    let reading: QuotaReading
    var refill: QuotaRefill? = nil
    let openDetails: () -> Void

    var body: some View {
        let runway = QuotaRunway(reading)
        let activeRefill = runway.isOld ? nil : refill
        Button(action: openDetails) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(reading.window.agent.shortName) \(reading.window.label)")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    HStack(spacing: 5) {
                        Text(runway.remaining == nil ? "—" : reading.percentLabel)
                            .font(.herdwayMono.weight(.semibold))
                            .foregroundStyle(runway.isOld ? Color.secondary : (reading.tint == .accentColor ? Color.primary : reading.inkTint))
                        if let tail = compactTail(runway: runway, refill: activeRefill) {
                            Text("· \(tail)")
                                .font(.herdwayMono)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                if !runway.isOld && runway.remaining != nil {
                    RunwayBar(runway: runway, tint: reading.tint, height: 4)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuBarCardButtonStyle(tint: reading.tint, radius: 8, showsSurface: false))
        .help(reading.help)
        .accessibilityLabel("\(reading.window.agent.displayName) \(reading.window.label): \(activeRefill?.sentence ?? runway.sentence)")
        .accessibilityHint("Opens quota details")
    }

    private func compactTail(runway: QuotaRunway, refill: QuotaRefill?) -> String? {
        if refill != nil { return "refilled" }
        if runway.isOld { return runway.ageClause ?? "cached" }
        if let reset = runway.resetClause {
            var trimmed = reset
            for prefix in ["resets in ", "Resets in ", "resets ", "Resets "] {
                if trimmed.hasPrefix(prefix) {
                    trimmed = String(trimmed.dropFirst(prefix.count))
                    break
                }
            }
            return trimmed
        }
        return nil
    }
}

/// One agent's windows in the menu bar: for each, what is left, a bar with a tick where an even pace would leave
/// it, and one sentence. An old reading is one faded line with its time, and no pace (EXPERIENCE_PLAN §5.1).
struct QuotaSummaryCard: View {
    let summary: QuotaAgentSummary
    let openDetails: () -> Void
    /// Windows that have just started again, by id (`QuotaRefill`).
    var refills: [String: QuotaRefill] = [:]

    var body: some View {
        if let lead = summary.primary {
            Button(action: openDetails) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(summary.readings) { reading in
                        RunwayRow(reading: reading, refill: refills[reading.id])
                    }
                    // How old the readings are, said once per agent: its windows come from one cached snapshot.
                    // An old row already says "as of" itself.
                    if lead.isFresh, let age = QuotaRunway.age(lead.window.fetchedAt, now: lead.now) {
                        Text(age.prefix(1).uppercased() + age.dropFirst() + " from \(summary.agent.displayName)'s own records")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(MenuBarCardButtonStyle(tint: lead.tint, radius: 10))
            .help(summary.readings.map(\.help).joined(separator: "\n\n"))
            .accessibilityHint("Opens quota details")
        }
    }
}

/// One window as a standalone compact instrument row.
struct RunwayRow: View {
    let reading: QuotaReading
    var refill: QuotaRefill? = nil
    var showsAgent = true

    var body: some View {
        let runway = QuotaRunway(reading)
        let tint = reading.tint
        let ink = reading.inkTint
        // The refill replaces the pace line while it lasts: right after a reset any window is "slower than an even
        // pace", and the news is that it is full again.
        let refill = runway.isOld ? nil : self.refill
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(showsAgent ? "\(reading.window.agent.shortName) · \(reading.window.label)" : reading.window.label)
                    .font(.callout.weight(.semibold)).foregroundStyle(.primary).lineLimit(showsAgent ? 1 : 2)
                if showsAgent, let scope = reading.scopeDetail, reading.window.scopeLabel != nil {
                    Text(scope).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(runway.remaining == nil ? "—" : runway.isOld ? "\(reading.percentLabel) \(runway.ageClause ?? "cached")" : "\(reading.percentLabel) left")
                    .font(.herdwayMono.weight(.semibold))
                    .foregroundStyle(runway.isOld ? Color.secondary : ink)
                if runway.isOld { Image(systemName: "clock").font(.caption).foregroundStyle(.secondary) }
            }
            if !runway.isOld && runway.remaining != nil {
                HStack(spacing: 8) {
                    RunwayBar(runway: runway, tint: tint)
                    if let reset = runway.resetClause {
                        Text(reset).font(.herdwayMono).foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
            if let refill {
                Label(refill.sentence, systemImage: "arrow.clockwise").font(.caption.weight(.medium))
                    .foregroundStyle(Color.positive)
            } else if let line = runway.paceLine {
                Text(line).font(.caption.weight(.medium)).foregroundStyle(runway.tone.color)
                    .fixedSize(horizontal: false, vertical: true)
            } else if runway.isOld, let reset = runway.resetClause {
                Text(reset.prefix(1).uppercased() + reset.dropFirst()).font(.caption2).foregroundStyle(.secondary)
            } else if reading.hasReset {
                Text(reading.resetLabel).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(reading.window.agent.displayName) \(reading.window.label): \(refill?.sentence ?? runway.sentence)"
                            + (runway.isOld ? "" : runway.ageClause.map { ", \($0)" } ?? ""))
    }
}

struct MenuBarQuotaLabel: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        // Reads two properties and sorts nothing. The whole title — which window leads, what is left of it,
        // when it resets, when the agent cached it — is built once per reading in `AppModel.refreshMenuQuota`,
        // so the status item is invalidated only when its text actually changes.
        let menu = model.menuQuota
        // A live session that has stopped for you (T81): a dot on the ring, and its name first on the hover.
        // `waitingForYou` changes only when a session starts or stops waiting, so the item is still redrawn
        // only when what it shows has changed.
        let waiting = LiveStateCopy.headline(waiting: model.waitingForYou)
        let help = (waiting.map { $0 + "\n" } ?? "") + menu.help
        // The ring is the reading — the arc is what is left — so the icon says the number before the title
        // does, and an icon-only item still says it. The gauge symbol stays for a Mac with nothing cached.
        if menu.isEmpty {
            Image(systemName: waiting == nil ? menu.symbol : "hand.raised")
                .accessibilityLabel(waiting.map { "Herdway: \($0)" } ?? "Herdway")
                .help(waiting ?? "Herdway · quota and agent activity")
        } else if model.preferences.showMenuBarQuota {
            // `.titleAndIcon`, said out loud: a `MenuBarExtra` draws a plain `Label` as its icon alone, so from round
            // 10 until round 14 the title this setting promises — `72% · 5d` — was never on screen, only the ring in
            // a 32 pt slot. Measured on macOS 27 with a throwaway copy of this label: 32 pt without the style,
            // 92 pt with it for `72% · 5d`, 386 pt for the detailed sentence (docs/OPEN_QUESTIONS.md Q25).
            Label { Text(menu.title) } icon: { Image(nsImage: MenuBarRing.image(remaining: menu.remaining, severity: menu.severity, attention: waiting != nil)) }
                .labelStyle(.titleAndIcon)
                .help(help)
        } else {
            Image(nsImage: MenuBarRing.image(remaining: menu.remaining, severity: menu.severity, attention: waiting != nil))
                .accessibilityLabel(waiting.map { "\(menu.title); \($0)" } ?? menu.title).help(help)
        }
    }
}
