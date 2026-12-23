import SwiftUI

/// The Doctor: at most three things worth doing first, then everything else in three named buckets.
///
/// It used to open on four counts of one list — a badge of 25, "25 at medium severity or higher", three
/// disposition cards and "46 of 46" — and a "Start here" card with no way to say "I've seen this". It now leads
/// with **Next up** (`DoctorTriage.nextUp`), every count uses the words of `FindingBucket`, and a finding can be
/// marked reviewed so the badge can reach zero without touching a file (EXPERIENCE_PLAN T69, T70).
struct DoctorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bucketFilter: FindingBucket?
    @State private var dispositionFilter: FindingDisposition?
    @State private var severityFilter: FindingSeverity?
    @State private var categoryFilter: FindingCategory?
    @State private var agentFilter: AgentKind?
    @State private var showingReviewed = false
    @State private var search = ""
    @State private var expanded: Set<String> = []
    /// The two quieter buckets start folded: they are there when wanted and out of the way when not.
    @State private var openBuckets: Set<FindingBucket> = []
    @State private var showingLimits = false

    /// Everything that matches the filters, highest first. Reviewed findings are listed only under Reviewed.
    private var rows: [DoctorFinding] {
        DoctorTriage.ranked(model.findings.filter { finding in
            guard let bucket = FindingReviews.bucket(finding, reviews: model.reviews) else { return false }
            return (bucketFilter == nil || bucket == bucketFilter) && matches(finding)
        })
    }

    /// The search box and the filter menu, applied to one finding — the bucket aside, which is a list of its own.
    private func matches(_ finding: DoctorFinding) -> Bool {
        Self.matches(finding, search: search, disposition: dispositionFilter, severity: severityFilter,
                     category: categoryFilter, agent: agentFilter)
    }

    /// Pure, so both lists ask the same question: Reviewed used to be drawn from the unfiltered array, and typing
    /// in the search box beside "Filters (1)" changed nothing on the page.
    nonisolated static func matches(_ finding: DoctorFinding, search: String, disposition: FindingDisposition?,
                                    severity: FindingSeverity?, category: FindingCategory?, agent: AgentKind?) -> Bool {
        (disposition == nil || finding.disposition == disposition) &&
        (severity == nil || finding.severity == severity) &&
        (category == nil || finding.category == category) &&
        (agent == nil || finding.agent == agent) &&
        // Paths as the cards print them too (`~/…`), which a search for that text did not find.
        (search.isEmpty || ([finding.title, finding.detail] + finding.paths + finding.paths.map(FS.abbreviate)).contains { $0.localizedStandardContains(search) })
    }

    private var isFiltered: Bool {
        bucketFilter != nil || dispositionFilter != nil || severityFilter != nil || categoryFilter != nil
            || agentFilter != nil || !search.isEmpty
    }
    private var scanning: Bool { model.state(.doctor, hasValue: model.hasLanded(.doctor)) == .scanning }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !model.resolvedOutcomes.isEmpty && !showingReviewed {
                        SectionHeading(title: "Just fixed", symbol: "checkmark.seal.fill", tint: .positive)
                        ForEach(model.resolvedOutcomes.prefix(3)) { outcome in
                            FixOutcomeStrip(outcome: outcome, showTitle: true)
                        }
                    }
                    if showingReviewed {
                        reviewedList
                    } else if isFiltered {
                        filteredList
                    } else {
                        triage
                    }
                }
                .padding(.horizontal, Metrics.pagePadding).padding(.vertical, 22)
                .frame(maxWidth: Metrics.readableWidth)
                .frame(maxWidth: .infinity)
            }
            footer
        }
        // A narrow sizing probe can wrap every filter onto its own line. Let the split pane
        // set the viewport before measuring those filters, so the title and footer stay visible.
        .takingOfferedSpace()
        .background(HerdwayTheme.canvas)
        .herdwaySearchable(text: $search, prompt: "Search findings or paths")
        .sheet(isPresented: $showingLimits) { HerdwayLimitsView() }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: SidebarSection.doctor.title,
                       subtitle: scanning ? ScanCopy.scanning(.doctor) : nil,
                       symbol: SidebarSection.doctor.symbol) {
                Button { showingLimits = true } label: {
                    Label("What Herdway can solve", systemImage: "questionmark.circle")
                }
                .buttonStyle(.inlineLink).font(.callout)
                if !scanning {
                    Divider().frame(height: 16)
                    filterMenu
                }
            }
            if !scanning {
                let counts = model.findingCounts
                FlowRow(spacing: 4, rowSpacing: 6) {
                    WorkspaceTab(title: "All", symbol: "list.bullet", selected: bucketFilter == nil && !showingReviewed) {
                        showingReviewed = false
                        bucketFilter = nil
                    }
                    ForEach(FindingBucket.allCases, id: \.self) { bucket in
                        let count = counts[bucket] ?? 0
                        let selected = bucketFilter == bucket
                        WorkspaceTab(title: bucket.title, symbol: bucket.symbol, count: count, selected: selected) {
                            showingReviewed = false
                            bucketFilter = selected ? nil : bucket
                        }
                        .accessibilityLabel(bucket.phrase(count))
                        .accessibilityHint(selected ? "Shows all open findings" : "Shows only these findings")
                        .help(bucket.detail)
                    }
                    let reviewed = model.reviewedFindings.count
                    WorkspaceTab(title: "Reviewed", symbol: "checkmark.circle", count: reviewed, selected: showingReviewed) {
                        bucketFilter = nil
                        showingReviewed.toggle()
                    }
                    .disabled(reviewed == 0 && !showingReviewed)
                    .help("Reviewed findings return if they become more serious or disappear and come back.")
                }
                if let bucketFilter {
                    Label(bucketFilter.detail, systemImage: bucketFilter.symbol)
                        .font(.caption).foregroundStyle(.secondary)
                }
                let filters = [agentFilter?.displayName, categoryFilter?.label, severityFilter?.label, dispositionFilter?.title].compactMap { $0 }
                if !filters.isEmpty {
                    HStack {
                        Text(filters.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                        Button("Clear filters", action: clearFilters).buttonStyle(.inlineLink).font(.callout)
                    }
                }
            }
        }
        .pageGutter().padding(.top, 22).padding(.bottom, 12)
        .frame(maxWidth: Metrics.readableWidth)
        .frame(maxWidth: .infinity)
    }

    /// Severity, category, agent and kind of action, in one menu: four filters most visits never touch did not
    /// need four chips of their own at the top of the page.
    private var filterMenu: some View {
        let active = [severityFilter != nil, categoryFilter != nil, agentFilter != nil, dispositionFilter != nil].filter { $0 }.count
        return Menu {
            Picker("Severity", selection: $severityFilter) {
                Text("All severities").tag(FindingSeverity?.none)
                ForEach(FindingSeverity.allCases.reversed(), id: \.self) { Text($0.label).tag(Optional($0)) }
            }
            Picker("Category", selection: $categoryFilter) {
                Text("All categories").tag(FindingCategory?.none)
                ForEach(FindingCategory.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
            }
            Picker("Agent", selection: $agentFilter) {
                Text("All agents").tag(AgentKind?.none)
                ForEach(AgentKind.allCases) { Text($0.displayName).tag(Optional($0)) }
            }
            Picker("Action", selection: $dispositionFilter) {
                Text("Any action").tag(FindingDisposition?.none)
                ForEach(FindingDisposition.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
            }
            if isFiltered {
                Divider()
                Button("Clear filters", action: clearFilters)
            }
        } label: {
            Label(active > 0 ? "Filters (\(active))" : "Filter", systemImage: "line.3.horizontal.decrease.circle")
                .font(.callout.weight(active > 0 ? .medium : .regular))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(active > 0 ? HerdwayTheme.accentText : Color.secondary)
        .accessibilityLabel("Filter findings")
        .accessibilityValue(active > 0 ? "\(active) active" : "None")
    }

    // MARK: Next up, then the rest

    @ViewBuilder
    private var triage: some View {
        let next = model.nextUp
        let nextIDs = Set(next.map(\.id))
        let rest = DoctorTriage.ranked(model.findings.filter { !nextIDs.contains($0.id) })
        let byBucket = Dictionary(grouping: rest) { FindingReviews.bucket($0, reviews: model.reviews) }
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "Next up")
            if scanning && model.findings.isEmpty {
                emptyState
            } else if next.isEmpty {
                allTidy
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(next.enumerated()), id: \.element.id) { index, finding in
                        if index > 0 { Divider().padding(.horizontal, Metrics.cardPadding) }
                        FindingRow(finding: finding, expanded: expanded.contains(finding.id), nextUp: true) { toggle(finding.id) }
                            .id(finding.id)
                    }
                }
                .modifier(WorkspaceSurface())
            }
        }
        // The one spark "All tidy" earns, on the section that stays on screen while its cards leave.
        .celebrates(model.tidyMoments)
        if let more = byBucket[.needsYou], !more.isEmpty {
            bucketSection(.needsYou, rows: more, title: "Also needs you", collapsible: false)
        }
        if let later = byBucket[.whenYouHaveTime], !later.isEmpty {
            // "Also" when Next up already holds some of them, so this count and the pill's do not read as two
            // counts of one list.
            let someAbove = next.contains { FindingBucket.of($0) == .whenYouHaveTime }
            bucketSection(.whenYouHaveTime, rows: later, title: someAbove ? "Also when you have time" : FindingBucket.whenYouHaveTime.title,
                          collapsible: true)
        }
        if let aware = byBucket[.forAwareness], !aware.isEmpty {
            bucketSection(.forAwareness, rows: aware, title: FindingBucket.forAwareness.title, collapsible: true)
        }
    }

    private func bucketSection(_ bucket: FindingBucket, rows: [DoctorFinding], title: String, collapsible: Bool) -> some View {
        let open = !collapsible || openBuckets.contains(bucket)
        return VStack(alignment: .leading, spacing: 10) {
            let heading = HStack(spacing: 8) {
                if collapsible {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                }
                Text(title).font(.herdwaySectionTitle)
                Text(rows.count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(minHeight: 28).contentShape(Rectangle())
            if collapsible {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                        if open { openBuckets.remove(bucket) } else { openBuckets.insert(bucket) }
                    }
                } label: { heading }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title), \(Format.count(rows.count, "finding"))")
                .accessibilityValue(open ? "Expanded" : "Collapsed")
            } else {
                heading.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            }
            if open { cards(rows) }
        }
    }

    private var filteredList: some View {
        let rows = self.rows
        let activeCount = model.findingCounts.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 14) {
            SectionHeading(title: bucketFilter?.title ?? "Matching findings", symbol: "list.bullet.rectangle", tint: .secondary) {
                Text("\(rows.count) of \(activeCount)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            if rows.isEmpty { emptyState } else { cards(rows) }
        }
    }

    private var reviewedList: some View {
        let everything = model.reviewedFindings
        let reviewed = everything.filter(matches)
        return VStack(alignment: .leading, spacing: 14) {
            SectionHeading(title: "Reviewed", symbol: "checkmark.circle", tint: .accentColor) {
                if !reviewed.isEmpty {
                    // What is listed, so with a search or a filter on it says "these" rather than promising the ones it hides.
                    Button(reviewed.count == everything.count ? "Restore all" : "Restore these") { Task { await model.restoreReview(reviewed) } }
                        .buttonStyle(.inlineLink).font(.callout)
                }
            }
            Text("Reviewing changes nothing on disk. A reviewed finding comes back by itself if it becomes more serious, or if it goes away and later returns.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if everything.isEmpty {
                EmptyHint(title: "Nothing reviewed", detail: "Findings you mark reviewed are listed here, with a way to bring each one back.", symbol: "checkmark.circle")
            } else if reviewed.isEmpty {
                EmptyHint(title: "No reviewed finding matches", detail: "Clear the search or the filters to see the \(everything.count) you have reviewed.", symbol: "magnifyingglass")
            } else {
                cards(reviewed)
            }
        }
    }

    @ViewBuilder
    private func cards(_ rows: [DoctorFinding]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(Self.cards(rows).enumerated()), id: \.element.id) { index, group in
                if index > 0 { Divider().padding(.horizontal, Metrics.cardPadding) }
                Group {
                    if group.isGrouped {
                        FindingGroupCard(group: group, expanded: expanded.contains(group.id)) { toggle(group.id) }
                    } else {
                        FindingRow(finding: group.findings[0], expanded: expanded.contains(group.id)) { toggle(group.id) }
                    }
                }
                .id(group.id)
            }
        }
        .modifier(WorkspaceSurface())
    }

    /// The cards in the order they are drawn. Partitioned by urgency before a shared cause is gathered, so a
    /// low-severity member cannot pull a high-severity finding below another category's low findings.
    nonisolated static func cards(_ rows: [DoctorFinding]) -> [FindingGroup] {
        FindingSeverity.allCases.reversed().flatMap { severity in
            DoctorFinding.grouped(rows.filter { $0.severity == severity })
        }
    }

    /// Next up is empty. What it says follows what is left, so it never invents something to do.
    private var allTidy: some View {
        let later = model.findingCounts[.whenYouHaveTime] ?? 0
        return HStack(spacing: 16) {
            HerdwayIllustration(artwork: .welcome, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.findings.isEmpty ? "No findings in this scan" : "No urgent findings")
                    .font(.system(size: 16, weight: .semibold)).tracking(-0.2)
                Text(model.findings.isEmpty
                     ? "This scan covers the data Herdway could read. It cannot certify your setup as safe."
                     : later > 0 ? "\(Format.count(later, "lower-priority finding")) available below."
                     : "You can still inspect observations and reviewed findings.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 740, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if scanning {
                EmptyHint(title: ScanCopy.scanning(.doctor),
                          detail: "Doctor checks your setup after every scan.",
                          symbol: "stethoscope")
            } else {
                HerdwayIllustration(artwork: .inspect, size: 112)
                    .padding(.bottom, 4)
                Text("No findings match")
                    .font(.system(size: 17, weight: .semibold)).tracking(-0.2)
                Text("Clear your filters to see everything from this scan.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 380)
                if isFiltered {
                    Button("Show all findings", action: clearFilters)
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                }
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
        .accessibilityElement(children: .contain)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: 15)).foregroundStyle(HerdwayTheme.accentText)
            Text("Preview changes before applying them. Undo supported edits with ⌘Z.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Backups & undo") { model.openBackupsSettings() }.font(.caption.weight(.medium)).buttonStyle(.inlineLink)
        }
        .padding(.horizontal, Metrics.pagePadding).padding(.vertical, 11)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func toggle(_ id: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        }
    }

    private func clearFilters() {
        bucketFilter = nil; dispositionFilter = nil; severityFilter = nil; categoryFilter = nil; agentFilter = nil; search = ""
    }
}

struct FindingRow: View {
    @EnvironmentObject private var model: AppModel
    let finding: DoctorFinding
    let expanded: Bool
    /// Drawn as one of the Doctor's "Next up" cards: the first sentence, one primary action, Mark reviewed.
    var nextUp = false
    let onToggle: () -> Void

    init(finding: DoctorFinding, expanded: Bool, nextUp: Bool = false, onToggle: @escaping () -> Void) {
        self.finding = finding
        self.expanded = expanded
        self.nextUp = nextUp
        self.onToggle = onToggle
    }

    private var reviewed: Bool { model.isReviewed(finding) && FindingBucket.of(finding) != .forAwareness }
    private var fixes: [FixAction] { expanded ? finding.fixes : Array(finding.fixes.prefix(nextUp ? 1 : 2)) }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            FindingMetadata(severity: finding.severity, agent: finding.agent)
            VStack(alignment: .leading, spacing: 8) {
                FindingDisclosure(title: finding.title, expanded: expanded, onToggle: onToggle) {
                    if !nextUp { FindingDispositionBadge(disposition: finding.disposition) }
                    if reviewed { ReviewedBadge() }
                }
                // A Next-up card says the finding's first sentence and stops; the rest is one click away. No copy
                // was written per finding kind for this: it is the finding's own words, cut at its first full stop.
                Text(expanded || !nextUp ? finding.detail : finding.leadSentence).font(.callout).foregroundStyle(.secondary)
                    .lineSpacing(2).lineLimit(expanded ? nil : 2).textSelection(.enabled)
                    .frame(maxWidth: 740, alignment: .leading)
                // Visible whether or not the card is expanded: "did that do anything?" is why the button was
                // pressed, and the answer should not be behind a disclosure.
                if let outcome = model.outcome(for: finding) { FixOutcomeStrip(outcome: outcome) }
                if expanded {
                    if let limitation = finding.limitation {
                        Label(limitation.explanation, systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !finding.evidence.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Evidence").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            // By position: two lines of evidence can read the same — two dropped skills that share
                            // a name — and a duplicate id leaves SwiftUI's rows undefined.
                            ForEach(Array(finding.evidence.enumerated()), id: \.offset) {
                                Text($0.element).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        .herdwayWell()
                    }
                    ForEach(finding.paths, id: \.self) { PathLink(path: $0) }
                }
                // The header opens the card; a second "Details" link at the far end of this row did the same.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        MCPDiagnosisRouteButton(finding: finding)
                        FixButtons(fixes: fixes, finding: finding, prominentFirst: nextUp)
                        ReviewButton(findings: [finding])
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        MCPDiagnosisRouteButton(finding: finding)
                        FixButtons(fixes: fixes, finding: finding, prominentFirst: nextUp)
                        ReviewButton(findings: [finding])
                    }
                }
            }
        }
        .padding(Metrics.cardPadding)
    }
}

/// Mark reviewed, or Restore once reviewed, for one finding or a card's worth. Hidden for awareness-only
/// findings: they never count, so a review would change nothing anyone can see.
struct ReviewButton: View {
    @EnvironmentObject private var model: AppModel
    let findings: [DoctorFinding]

    private var reviewable: [DoctorFinding] { findings.filter { FindingBucket.of($0) != .forAwareness } }
    private var unreviewed: [DoctorFinding] { reviewable.filter { !model.isReviewed($0) } }

    var body: some View {
        if !reviewable.isEmpty {
            if unreviewed.isEmpty {
                Button("Restore") {
                    Task {
                        await model.restoreReview(reviewable)
                        HerdwayAccessibility.announce("Restored. It counts again.")
                    }
                }
                .buttonStyle(.inlineLink).font(.caption.weight(.medium))
                .help("Count this again")
            } else {
                Button(unreviewed.count > 1 ? "Mark all \(unreviewed.count) reviewed" : "Mark reviewed") {
                    Task {
                        await model.markReviewed(unreviewed)
                        HerdwayAccessibility.announce("Marked reviewed")
                    }
                }
                .buttonStyle(.inlineLink).font(.caption.weight(.medium))
                .help("Nothing on disk changes. It stops counting until its evidence changes; Restore brings it back.")
            }
        }
    }
}

private struct ReviewedBadge: View {
    var body: some View {
        Label("Reviewed", systemImage: "checkmark.circle")
            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color.secondary.opacity(0.12), in: Capsule())
    }
}

/// Several findings with one cause, as one card.
///
/// The Doctor listed one card per file for a cause that produced several — two HTTP servers nobody benched,
/// read as two problems. The shared sentence is printed once at the top and each file keeps its own row and
/// its own fixes, so nothing is hidden and no number moves: the counts all still read the findings, not the cards.
struct FindingGroupCard: View {
    @EnvironmentObject private var model: AppModel
    let group: FindingGroup
    let expanded: Bool
    let onToggle: () -> Void

    init(group: FindingGroup, expanded: Bool, onToggle: @escaping () -> Void) {
        self.group = group
        self.expanded = expanded
        self.onToggle = onToggle
    }

    private func isReviewed(_ finding: DoctorFinding) -> Bool {
        model.isReviewed(finding) && FindingBucket.of(finding) != .forAwareness
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            FindingMetadata(severity: group.severity, agent: group.agent)
            VStack(alignment: .leading, spacing: 8) {
                FindingDisclosure(title: group.title, expanded: expanded, onToggle: onToggle) {
                    Text(Format.count(group.findings.count, "item"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Text(group.detail).font(.callout).foregroundStyle(.secondary)
                    .lineSpacing(2).lineLimit(expanded ? nil : 2).textSelection(.enabled)
                    .frame(maxWidth: 740, alignment: .leading)
                ForEach(group.findings) { finding in
                    Divider()
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(finding.title).font(.callout.weight(.medium)).lineLimit(expanded ? nil : 2)
                            HStack {
                                if group.agent == nil, let agent = finding.agent { AgentBadge(agent: agent) }
                                FindingDispositionBadge(disposition: finding.disposition)
                                if group.severitiesDiffer { SeverityBadge(severity: finding.severity) }
                                if isReviewed(finding) { ReviewedBadge() }
                            }
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 6) {
                            MCPDiagnosisRouteButton(finding: finding)
                            FixButtons(fixes: expanded ? finding.fixes : Array(finding.fixes.prefix(1)), finding: finding)
                        }
                    }
                    if let outcome = model.outcome(for: finding) { FixOutcomeStrip(outcome: outcome) }
                    if expanded {
                        if let limitation = finding.limitation {
                            Label(limitation.explanation, systemImage: "info.circle")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if !finding.evidence.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Evidence").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                ForEach(Array(finding.evidence.enumerated()), id: \.offset) {
                                    Text($0.element).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            .herdwayWell()
                        }
                        ForEach(finding.paths, id: \.self) { PathLink(path: $0) }
                    }
                }
                ReviewButton(findings: group.findings)
            }
        }
        .padding(Metrics.cardPadding)
    }
}

/// Keep the priority and agent on one scan line across individual and grouped findings.
private struct FindingMetadata: View {
    let severity: FindingSeverity
    let agent: AgentKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SeverityBadge(severity: severity)
            if let agent { AgentBadge(agent: agent) }
        }
        .frame(width: AgentBadge.columnWidth + 8, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct FindingDisclosure<Metadata: View>: View {
    let title: String
    let expanded: Bool
    let onToggle: () -> Void
    @ViewBuilder let metadata: () -> Metadata

    var body: some View {
        Button(action: onToggle) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(.herdwaySectionTitle).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                metadata().fixedSize()
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 12).accessibilityHidden(true)
            }
            .frame(minHeight: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(title)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// Opens the selected server's explanation. Routing never launches a server; the inspector holds the
/// explicit check action and its transport-specific authority text.
private struct MCPDiagnosisRouteButton: View {
    @EnvironmentObject private var model: AppModel
    let finding: DoctorFinding

    var body: some View {
        if let server = MCPFindingRoute.server(for: finding, in: model.inventory) {
            Button("Diagnose this server") { model.open(.mcpServer(server.id)) }
                .controlSize(.small)
                .accessibilityLabel("Diagnose \(server.name) for \(server.agent.displayName)")
        }
    }
}
