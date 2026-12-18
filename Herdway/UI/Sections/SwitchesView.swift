import SwiftUI

/// Which setting is behind a number, and whether the setting on screen is the one the sessions ran with.
///
/// Two columns for every switch: *configured*, from the file that sets it, and *effective*, from the records
/// the agents wrote. Round 2 read `settings.json`, saw `effortLevel: xhigh`, and reported it as the level in
/// force; 75 % of this Mac's requests had run at `max`. A file is what was asked for, not what happened.
///
/// Nothing in this view writes anything. Each row names the file that would have to be edited and opens it.
struct SwitchesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var agentFilter: AgentKind? = nil
    @State private var onlyDisagreements = false

    private var scoped: [SwitchRecord] {
        model.switches.filter { agentFilter == nil || $0.agent == agentFilter }
    }

    private var agents: [AgentKind] {
        AgentKind.allCases.filter { a in model.switches.contains { $0.agent == a } }
    }

    var body: some View {
        let settings = scoped
        let rows = settings.filter { !onlyDisagreements || $0.agreement == .disagrees }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header(settings)
                if rows.isEmpty {
                    // `switches` is produced by the quota phase, so until that has landed there is no such
                    // thing as "no switches read" — only "not read yet".
                    let scanning = model.state(.settings, hasValue: !model.switches.isEmpty) == .scanning
                    EmptyHint(title: scanning ? ScanCopy.scanning(.settings) : (model.switches.isEmpty ? "No settings found" : "No matching settings"),
                              detail: scanning ? "Reading settings and session records." : (model.switches.isEmpty ? "Herdway hasn’t found any supported settings on this Mac." : "Clear the filters to see every setting."),
                              symbol: "slider.horizontal.3")
                        .frame(height: 220)
                    if !model.switches.isEmpty {
                        Button("Show all settings") {
                            agentFilter = nil
                            onlyDisagreements = false
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    ForEach(agents.filter { a in rows.contains { $0.agent == a } }, id: \.self) { agent in
                        let agentRows = rows.filter { $0.agent == agent }
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                AgentMonogram(agent: agent, size: 22)
                                Text(agent.displayName).font(.herdwaySectionTitle)
                                Spacer()
                                Text(Format.count(agentRows.count, "setting"))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(Array(agentRows.enumerated()), id: \.element.id) { index, row in
                                if index > 0 { Divider() }
                                SwitchRow(record: row)
                            }
                        }
                        .herdwayCard(radius: Metrics.cardRadius, padding: Metrics.cardPadding)
                    }
                }
            }
            .pageGutter().padding(.vertical, 20)
            .frame(maxWidth: Metrics.readableWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(HerdwayTheme.canvas)
        .onChange(of: agents) {
            if let agentFilter, !agents.contains(agentFilter) { self.agentFilter = nil }
        }
    }

    /// Keep all three counts for the selected agent visible while reviewing just the differences.
    private func header(_ settings: [SwitchRecord]) -> some View {
        let matches = settings.filter { $0.agreement == .agrees }.count
        let differences = settings.filter { $0.agreement == .disagrees }.count
        let incomparable = settings.filter { $0.agreement == .notComparable }.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Text("Settings comparison").font(.herdwayPageTitle)
                    .noteHelp(ScreenNote.switchesReadOnly)
                Spacer(minLength: 6)
                Picker("Agent", selection: $agentFilter) {
                    Text("All agents").tag(AgentKind?.none)
                    ForEach(agents) { Text($0.displayName).tag(AgentKind?.some($0)) }
                }
                .fixedSize()
                Toggle("Only differences", isOn: $onlyDisagreements)
                    .toggleStyle(.checkbox)
            }
            if !settings.isEmpty {
                HStack(spacing: 16) {
                    Label(Format.count(differences, "difference"), systemImage: "arrow.left.arrow.right")
                        .foregroundStyle(differences > 0 ? HerdwayTheme.signal : Color.secondary)
                    Label(Format.count(matches, "match", "matches"), systemImage: "equal")
                    Label("\(incomparable) can’t be compared", systemImage: "questionmark")
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SwitchRow: View {
    @EnvironmentObject private var model: AppModel
    let record: SwitchRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(record.title).font(.body.weight(.semibold))
                Text(record.key)
                    .font(.herdwayMono)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Label(agreementLabel, systemImage: agreementSymbol)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(record.agreement == .disagrees ? HerdwayTheme.signal : Color.secondary)
                    .fixedSize()
                    .help(agreementHelp)
                    .accessibilityHint(agreementHelp)
            }
            Text(record.effect).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 740, alignment: .leading)
            HStack(alignment: .top, spacing: 16) {
                column(title: "Configured", value: record.configuredDisplay,
                       source: record.sourceFile.map { FS.abbreviate($0) },
                       muted: record.configured == nil, file: record.sourceFile)
                Divider()
                column(title: "Effective", value: record.effectiveDisplay,
                       source: record.effective != nil ? record.effectiveSource : record.effectiveGap,
                       muted: record.effective == nil,
                       highlighted: record.agreement == .disagrees)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 5)
            if let note = record.note {
                Text(note).font(.caption).foregroundStyle(record.agreement == .disagrees ? Color.caution : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 740, alignment: .leading)
            }
        }
    }

    private var agreementLabel: String {
        switch record.agreement {
        case .agrees: "Matches"
        case .disagrees: "Differs"
        case .notComparable: "Not comparable"
        }
    }

    private var agreementSymbol: String {
        switch record.agreement {
        case .agrees: "equal"
        case .disagrees: "arrow.left.arrow.right"
        case .notComparable: "questionmark"
        }
    }

    private var agreementHelp: String {
        // A row that knows what was actually compared says so; the three sentences below are the default.
        if let detail = record.agreementDetail { return detail }
        return switch record.agreement {
        case .agrees: "The file and the records say the same thing."
        case .disagrees: "The records disagree with the file."
        case .notComparable: record.effective == nil
            ? "Nothing records this switch, so there is nothing to compare the file with."
            : "The two are not directly comparable, so Herdway shows both rather than declaring either one wrong."
        }
    }

    /// One side of the comparison. The configured side names its file once, with the way to it beside the
    /// name: the row used to print the same path a second time, on a line of its own, to carry two buttons.
    private func column(title: String, value: String, source: String?, muted: Bool, file: String? = nil, highlighted: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(highlighted ? HerdwayTheme.signal : .secondary)
            Text(value)
                .font(.herdwayMono.monospacedDigit())
                .foregroundStyle(muted ? Color.secondary : Color.primary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let source {
                HStack(spacing: 5) {
                    // The effective side names the record fields it read in code spans (`permissionMode`), which printed
                    // their backticks; a file path on the configured side is printed exactly as written.
                    Text(file == nil ? HelpTopicView.markdown(source) : AttributedString(source))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let file {
                        Button { model.reveal(file) } label: { Image(systemName: "magnifyingglass.circle") }
                            .buttonStyle(.plain).foregroundStyle(HerdwayTheme.accentText).help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
                        Button { model.openInEditor(file) } label: { Image(systemName: "square.and.pencil") }
                            .buttonStyle(.plain).foregroundStyle(HerdwayTheme.accentText).help("Open in editor").accessibilityLabel("Open in editor")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
