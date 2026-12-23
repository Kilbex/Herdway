import SwiftUI
import Charts

struct SessionsView: View {
    @EnvironmentObject private var model: AppModel
    private var search: String {
        get { model.sessionQuery.search }
        nonmutating set { model.sessionQuery.search = newValue }
    }
    private var agentFilter: AgentKind? {
        get { model.sessionQuery.agent }
        nonmutating set { model.sessionQuery.agent = newValue }
    }
    private var projectFilter: SessionProjectScope {
        get { model.sessionQuery.project }
        nonmutating set { model.sessionQuery.project = newValue }
    }
    private var hideChildRuns: Bool {
        get { model.sessionQuery.hideChildRuns }
        nonmutating set { model.sessionQuery.hideChildRuns = newValue }
    }
    /// Runs the agent opened and never used are folded out of the table by default and counted in the strip,
    /// where one click brings them back. See `SessionRecord.isEmptyRun` and T35 in docs/PRIORITIES-7.md.
    private var showEmpty: Bool {
        get { model.sessionQuery.showEmpty }
        nonmutating set { model.sessionQuery.showEmpty = newValue }
    }
    private var selection: SessionRecord.ID? {
        get { model.sessionSelection }
        nonmutating set { model.sessionSelection = newValue }
    }
    @State private var selectionScope: SessionProjectScope = .all
    /// The inspector is a toggle now, not a consequence of selecting a row. Selecting a row opens the
    /// timeline pane below the table, and a 340–600 pt panel that opened at the same moment took the width
    /// the chart needs. `SessionInspector` itself is unchanged: it answers what this session *is*, the pane
    /// answers what shape it *had*.
    @State private var showInspector = false
    private var sortOrder: [KeyPathComparator<SessionRecord>] {
        get { model.sessionQuery.sortOrder }
        nonmutating set { model.sessionQuery.sortOrder = newValue }
    }
    /// The day the table is cut to from the activity calendar (T77), as local midnight; nil lists every day.
    private var dayFilter: Date? {
        get { model.sessionQuery.day }
        nonmutating set { model.sessionQuery.day = newValue }
    }
    /// How tall the pane under the table was last dragged to; 0 until it has been, which is the default division.
    @AppStorage("herdway.sessions.detailHeight") private var detailHeight: Double = 0
    /// The session whose timeline, or passages, the pane under the table shows.
    private var selectedSession: SessionRecord? { selection.flatMap { model.sessions.record(id: $0) } }
    /// The search inside the listed sessions' transcripts (T83). The field's text filters titles as it always
    /// has; this is what Return starts, and while it holds a query the table lists the sessions it found.
    @StateObject private var transcripts = TranscriptSearchController()
    @State private var transcriptID = UUID()
    /// Whether that search also reads tool calls and their output. Off: prompts and replies only.
    @State private var includeTools = false
    /// What the pane under the table shows for a session the search found: its passages, or its timeline.
    @State private var detailPane = DetailPane.passages
    /// The chip the table is cut to (RECORD_PLAN §4): ended on a limit, ended on an error, commands worth a look.
    private var chip: SessionChip? {
        get { model.sessionQuery.chip }
        nonmutating set { model.sessionQuery.chip = newValue }
    }
    /// An exact list the table is cut to — the Doctor's "Open those sessions" — and what the strip calls it.
    private var exact: SessionQuery.ExactList? {
        get { model.sessionQuery.exact }
        nonmutating set { model.sessionQuery.exact = newValue }
    }
    /// The records a block's "Show in conversation" asked the pane under the table for.
    @State private var recordFocus: RecordFocus?
    /// Which of the table's columns are showing: seven by default (`SessionColumn.isDefaultVisible`), the rest a
    /// right-click on the header or the Columns menu away. The choice outlives the window (`SessionColumnChoices`);
    /// widths and order are this table's own.
    @State private var columnCustomization = TableColumnCustomization<SessionRecord>()
    @AppStorage(SessionColumnChoices.defaultsKey) private var columnChoices = ""

    typealias ExactList = SessionQuery.ExactList

    enum DetailPane: String, CaseIterable, Identifiable {
        case passages, timeline
        var id: String { rawValue }
        var title: String { HerdwayL10n.string(self == .passages ? "Passages" : "Timeline") }
    }

    /// Whether the screen opens already searching the transcripts for its words, and whether it has yet.
    private let initialSearch: String
    private let opensSearchingTranscripts: Bool
    @State private var openedSearching = false
    @State private var navigationRevision: UInt64 = 0

    /// A test or scripted capture can start with a query. Normal navigation opens an empty field and reads
    /// no transcript until the person asks.
    init(search: String = "", searchingTranscripts: Bool = false) {
        initialSearch = search
        opensSearchingTranscripts = searchingTranscripts
    }

    /// With spawned runs hidden the table is a list of sessions, so a row shows what its whole subtree spent;
    /// with them shown the rows must be disjoint, so each shows only its own. The Tokens and Cost columns are
    /// declared against the own-usage key paths for the sort UI, so the totalling mode re-sorts by what it
    /// actually displays — otherwise the column ranks rows by a number it is not showing (46× apart, here).
    private var showsTotals: Bool { model.sessionList.entry?.key.query.hideChildRuns ?? hideChildRuns }

    private var rowKey: SessionListPresentation.Key {
        .init(version: model.sessionState.version, query: model.sessionQuery, day: dayInterval,
              transcriptRevision: transcripts.isActive ? transcripts.revision : nil,
              transcriptID: transcripts.isActive ? transcriptID : nil)
    }
    private var preparingRows: Bool { model.sessionList.entry?.key != rowKey }
    private var presented: SessionListPresentation { model.sessionList.entry?.value ?? SessionListPresentation() }

    /// What decides which sessions a transcript search reads: every filter but the words themselves.
    private struct ScopeKey: Equatable {
        var indexedAt: Date?
        var detailRevision: UInt64
        var publication: UInt64
        var count: Int
        var agent: AgentKind?
        var scope: SessionProjectScope
        var hideChildRuns: Bool
        var showEmpty: Bool
        var day: DateInterval?
        var chip: SessionChip?
        var exact: ExactList?
        var git: Set<String>?
    }
    private var scopeKey: ScopeKey {
        ScopeKey(indexedAt: model.sessions.indexedAt, detailRevision: model.sessionIndexRevision, publication: model.sessionState.version, count: model.sessions.sessions.count, agent: agentFilter, scope: projectFilter,
                 hideChildRuns: hideChildRuns, showEmpty: showEmpty, day: dayInterval, chip: chip, exact: exact,
                 git: chip == .editsUncommitted ? model.editFacts.uncommitted : nil)
    }

    /// The chosen day as the stretch of time the table keeps — cut by the calendar the activity calendar was built
    /// with, so the rows are exactly the ones its cell counted, on a 23- or 25-hour day too.
    private var dayInterval: DateInterval? { dayFilter.flatMap { model.activity.interval(of: $0) } }

    private var projectOptions: [SessionProjectOption] { model.sessionState.snapshot.presentation.projectOptions }
    private var rowSet: RowSet { presented.rows }
    private var rows: [SessionRecord] { rowSet.rows }

    /// The sessions a transcript search reads, and the spawned runs the table is hiding from it.
    struct SearchScope: Equatable, Sendable {
        var sessions: [SessionRecord] = []
        var hiddenRuns = 0
    }

    private var searchScope: SearchScope { presented.scope }
    @State private var searchedScope: ScopeKey?

    /// The sessions the table would list with nothing typed, which is what "the listed sessions" means to a
    /// transcript search, and how many spawned runs the same filters would add if they were shown. The count
    /// is stated beside the result: a run the table hides is a transcript nobody read.
    nonisolated static func searchScope(_ records: [SessionRecord], agent: AgentKind?, hideChildRuns: Bool,
                                        showEmpty: Bool, day: DateInterval? = nil, project: String? = nil,
                                        allowed: Set<String>? = nil, scope: SessionProjectScope? = nil) -> SearchScope {
        let listed = rowSet(records, search: "", agent: agent, hideChildRuns: hideChildRuns, showEmpty: showEmpty,
                            sortOrder: [], day: day, project: project, allowed: allowed, scope: scope).rows
        guard hideChildRuns else { return SearchScope(sessions: listed) }
        let withRuns = rowSet(records, search: "", agent: agent, hideChildRuns: false, showEmpty: showEmpty,
                              sortOrder: [], day: day, project: project, allowed: allowed, scope: scope).rows
        return SearchScope(sessions: listed, hiddenRuns: withRuns.count - listed.count)
    }

    /// The listed sessions a transcript search found the words in, in the table's own order. A finding counts
    /// only for the transcript as the index now sizes it, so a row never stands on a reading of a shorter file.
    nonisolated static func rows(found findings: [String: TranscriptSearch.Finding], in listed: RowSet) -> RowSet {
        RowSet(rows: listed.rows.filter { record in
            guard let finding = findings[record.id], finding.bytes == record.searchBytes, finding.revision == record.searchRevision,
                  case .searched(let result) = finding.outcome else { return false }
            return result.total > 0
        }, folded: listed.folded)
    }

    /// Whether the open conversation stays open after the rows changed.
    ///
    /// During a transcript search the rows are the sessions found at their current size, and a re-read — "Tool
    /// calls too", or a rescan that grew a running session's transcript — empties them until it lands. Treating that
    /// moment as "the row is gone" closed the passages the person was reading. A listed session closes only once its
    /// own transcript has been read again at its current size and holds no match.
    nonisolated static func keepsSelection(_ id: String, rows: [SessionRecord], searchScope: [SessionRecord]?,
                                           findings: [String: TranscriptSearch.Finding]) -> Bool {
        if rows.contains(where: { $0.id == id }) { return true }
        guard let searchScope, let record = searchScope.first(where: { $0.id == id }) else { return false }
        guard let finding = findings[id], finding.bytes == record.searchBytes, finding.revision == record.searchRevision else { return true }
        return false
    }

    /// What the table draws, and what was folded out of it.
    ///
    /// The count is the point: an empty run is hidden, never dropped. `folded` is over the records that pass
    /// every *other* filter, so filtering to one agent narrows the number in the strip with the table.
    struct RowSet: Equatable, Sendable {
        var rows: [SessionRecord] = []
        var folded = 0
    }

    /// The filter and the sort, as a function of their inputs so a test can call it.
    ///
    /// `nonisolated` for the same reason as `launchSelection` above: a `View`'s members are main-actor
    /// isolated, and one that is a pure function of its arguments should say so rather than trap on a
    /// dynamic isolation check the first time something off the main actor calls it.
    ///
    /// `day` keeps the records whose anchor — `ComparableTotals.anchor`, the instant the calendar and the daily chart
    /// put a record on a day by — falls inside it: from its start up to, not including, the next day's.
    ///
    /// `allowed`, when given, is the set of record ids a chip or an exact list lets through (`RecordedFacts.chipMatches`).
    nonisolated static func rowSet(_ records: [SessionRecord], search: String, agent: AgentKind?,
                                   hideChildRuns: Bool, showEmpty: Bool,
                                   sortOrder: [KeyPathComparator<SessionRecord>],
                                   day: DateInterval? = nil, project: String? = nil,
                                   allowed: Set<String>? = nil, scope: SessionProjectScope? = nil) -> RowSet {
        var matching: [SessionRecord] = []
        var folded = 0
        for s in records {
            if Task.isCancelled { return RowSet() }
            if let allowed, !allowed.contains(s.id) { continue }
            if let day {
                guard let anchor = ComparableTotals.anchor(s), anchor >= day.start, anchor < day.end else { continue }
            }
            guard (scope ?? SessionProjectScope(project: project)).contains(s),
                  (agent == nil || s.agent == agent), !hideChildRuns || !s.isChild,
                  // `localizedStandardContains`, the search Finder uses: "cafe" finds a session titled "Café planning",
                  // which the case-insensitive comparison alone did not.
                  search.isEmpty || s.title.localizedStandardContains(search) || s.projectPath.localizedStandardContains(search)
                    || (s.associatedProjectPath?.localizedStandardContains(search) ?? false) || s.firstPrompt.localizedStandardContains(search)
            else { continue }
            if s.isEmptyRun {
                folded += 1
                if !showEmpty { continue }
            }
            matching.append(s)
        }
        if Task.isCancelled { return RowSet() }
        return RowSet(rows: sorted(matching, hideChildRuns: hideChildRuns, sortOrder: sortOrder), folded: folded)
    }

    /// Just the rows, for the callers that do not draw the strip.
    nonisolated static func rows(_ records: [SessionRecord], search: String, agent: AgentKind?, hideChildRuns: Bool,
                                 showEmpty: Bool = true,
                                 sortOrder: [KeyPathComparator<SessionRecord>],
                                 day: DateInterval? = nil, project: String? = nil, scope: SessionProjectScope? = nil) -> [SessionRecord] {
        rowSet(records, search: search, agent: agent, hideChildRuns: hideChildRuns, showEmpty: showEmpty,
               sortOrder: sortOrder, day: day, project: project, scope: scope).rows
    }

    private nonisolated static func sorted(_ matching: [SessionRecord], hideChildRuns: Bool,
                                           sortOrder: [KeyPathComparator<SessionRecord>]) -> [SessionRecord] {
        // Remap every totalling comparator, including tie-breakers, to the values the rows display.
        guard !sortOrder.isEmpty else { return matching }
        guard hideChildRuns else { return matching.sorted(using: sortOrder) }
        return matching.sorted { lhs, rhs in
            for comparator in sortOrder {
                if comparator.keyPath == \SessionRecord.usage.total {
                    let left = lhs.usageWithChildren.total, right = rhs.usageWithChildren.total
                    if left != right { return comparator.order == .forward ? left < right : left > right }
                } else if comparator.keyPath == \SessionRecord.costEstimate {
                    let left = lhs.bestCost ?? -1, right = rhs.bestCost ?? -1
                    if left != right { return comparator.order == .forward ? left < right : left > right }
                } else if comparator.keyPath == \SessionRecord.filesChanged {
                    // The Files cell counts a session's spawned runs' files with its own here; a record not read sorts
                    // below one that changed nothing.
                    let left = (lhs.fileEdits == nil || lhs.fileEditsUnread == true) ? -1 : (lhs.filesChangedInTree ?? lhs.filesChanged ?? 0)
                    let right = (rhs.fileEdits == nil || rhs.fileEditsUnread == true) ? -1 : (rhs.filesChangedInTree ?? rhs.filesChanged ?? 0)
                    if left != right { return comparator.order == .forward ? left < right : left > right }
                } else {
                    let result = comparator.compare(lhs, rhs)
                    if result != .orderedSame { return result == .orderedAscending }
                }
            }
            return false
        }
    }

    /// Which session `-herdway.launchSession` names: a full record id, a bare session id, or `largest` for the
    /// biggest transcript in the index — the one T3's 200 ms acceptance is about.
    nonisolated static func launchSelection(_ wanted: String, in sessions: [SessionRecord]) -> SessionRecord.ID? {
        if wanted == "largest" {
            return sessions.filter { !$0.transcriptPath.hasPrefix("db:") }.max { $0.transcriptBytes < $1.transcriptBytes }?.id
        }
        return sessions.first { $0.id == wanted || $0.sessionId == wanted }?.id
    }

    var body: some View {
        // Vertical, not horizontal: the chart wants up to 300 bars, and beside the table neither would fit at 1440 pt.
        // `HooksView` splits the same way for the same reason.
        //
        // `StackedPanes`, not `VSplitView`: under the unified toolbar the split view left a band of bare canvas as
        // tall as the toolbar between the table and the pane below it, at the window's default size (T85).
        //
        // No page header: the toolbar names the page, and the 130 pt the header and its calendar took — and gave back
        // whenever a row was selected, moving the table under the pointer — are rows of the table now. The calendar
        // is the Day filter's popover.
        StackedPanes(bottomHeight: Binding(get: { detailHeight > 0 ? detailHeight : nil }, set: { detailHeight = $0 ?? 0 }),
                     topMinimum: Self.topMinimum, bottomMinimum: 340, showsBottom: selectedSession != nil) {
            VStack(spacing: 0) {
                searchControls
                header
                if model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) == .scanning {
                    EmptyHint(title: ScanCopy.scanning(.sessions), detail: "Claude transcripts, Codex rollouts, Antigravity conversations and OpenCode/Copilot databases within the history window appear here.", symbol: "clock.arrow.circlepath")
                } else if model.sessions.sessions.isEmpty {
                    EmptyHint(title: "No sessions in this history window",
                              detail: "Start a conversation in a supported coding agent, then refresh. For older conversations, extend the history window in Settings.",
                              symbol: "clock.arrow.circlepath", actionTitle: "Open history settings",
                              action: { model.openSettings(pane: .scans) })
                } else if preparingRows, rows.isEmpty, model.sessionList.entry?.key.query != model.sessionQuery {
                    EmptyHint(title: "Preparing sessions…", detail: "Your conversations will appear here. You can keep exploring.", symbol: "hourglass")
                } else if rows.isEmpty, let query = transcripts.query {
                    // A transcript search with no row to show yet, or none at all. The strip above carries the
                    // coverage; this says the same conclusion at the size of the empty table, with the two ways on.
                    let summary = transcriptSummary
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        // At its own height, so the ways on sit under the sentence they follow from rather than
                        // at the foot of the pane.
                        EmptyHint(title: transcripts.phase == .scanning ? TranscriptSearchCopy.searching
                                      : TranscriptSearchCopy.headline(summary, query: query, phase: transcripts.phase),
                                  detail: TranscriptSearchCopy.emptyDetail(summary, query: query, phase: transcripts.phase),
                                  symbol: "text.magnifyingglass")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            if transcripts.phase != .scanning, !includeTools {
                                Button(TranscriptSearchCopy.toolsSwitch) { includeTools = true }.buttonStyle(.bordered)
                            }
                            if transcripts.phase != .scanning, hideChildRuns, summary.hiddenRuns > 0 {
                                Button("Search spawned runs too") { hideChildRuns = false }.buttonStyle(.bordered)
                            }
                            Button("End search") { endTranscriptSearch() }.buttonStyle(.bordered)
                        }
                        .padding(.bottom, 30)
                        Spacer(minLength: 0)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rows.isEmpty {
                    // Every match folded away is not "no matching sessions": the count is what the fold
                    // promises to keep, so the hint says what was matched and offers to draw it.
                    let folded = rowSet.folded
                    VStack(spacing: 0) {
                        if folded > 0 {
                            EmptyHint(title: SessionCoverageCopy.allMatchesEmptyTitle(folded),
                                      detail: SessionCoverageCopy.emptyRunHelp, symbol: "circle.dashed")
                            Button("Show \(Format.count(folded, "empty run"))") { showEmpty = true }
                                .buttonStyle(.bordered).padding(.bottom, 30)
                        } else if let day = dayFilter {
                            // A day with nothing to list says why — not indexed, nothing started, only spawned runs —
                            // rather than "no matching sessions" under a day the calendar showed as busy.
                            let cell = model.activity.cell(for: day)
                            EmptyHint(title: ActivityCalendarCopy.emptyDayTitle(day, cell: cell, calendar: model.activity.calendar),
                                      // Every filter that can empty the day: a chip or an exact list keeps spawned runs out
                                      // too, and with Hide spawned runs already off the sentence told the person to turn it off.
                                      detail: ActivityCalendarCopy.emptyDayDetail(cell, in: model.activity,
                                                                                   otherFilters: !search.isEmpty || agentFilter != nil || projectFilter != .all
                                                                                       || chip != nil || exact != nil || !hideChildRuns),
                                      symbol: "calendar")
                            HStack(spacing: 10) {
                                if hideChildRuns, (cell?.activity?.spawnedRuns ?? 0) > 0 {
                                    Button("Show spawned runs") { hideChildRuns = false }.buttonStyle(.bordered)
                                }
                                Button("Show every day") { setDay(nil) }.buttonStyle(.bordered)
                            }
                            .padding(.bottom, 30)
                        } else {
                            EmptyHint(title: "No matching sessions", detail: "These conditions narrow the list. Clear one to broaden it.", symbol: "magnifyingglass")
                                .fixedSize(horizontal: false, vertical: true)
                            ScrollView {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(model.sessionQuery.conditions(calendar: model.activity.calendar), id: \.condition) { item in
                                        HStack {
                                            Text(item.label).textSelection(.enabled)
                                            Spacer()
                                            Button("Clear") { model.sessionQuery.clear(item.condition) }
                                                .accessibilityLabel("Clear " + item.label)
                                        }
                                    }
                                    Button("Clear filters") { model.sessionQuery = SessionQuery(hideChildRuns: false, showEmpty: true) }
                                        .buttonStyle(.bordered)
                                }.padding()
                            }
                            .frame(maxWidth: 560)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    sessionTable
                }
            }
        } bottom: {
            if let s = selectedSession {
                VStack(spacing: 0) {
                    SessionDetailsView(controller: model.sessionDetails, session: s, showDetails: { showInspector = true })
                // The pane keeps enough height for the chart and the table shrinks above it — it scrolls its rows —
                // down to the 760 pt window; `StackedPaneMetrics.bottomHeight` holds both to their minimums.
                if let focus = recordFocus, focus.sessionID == s.id, case .edits(let path, let sources) = focus.kind {
                    // A Changed row's "Show in conversation": every recorded change to that file, the session's and
                    // its spawned runs', read from their transcripts now.
                    SessionEditsPane(session: s, path: path, sources: sources.compactMap { model.sessions.record(id: $0) },
                                     onClose: { recordFocus = nil })
                } else if let focus = recordFocus, focus.sessionID == s.id {
                    // A block's "Show in conversation": the records it is about, read from the transcript now.
                    SessionRecordsPane(session: s, focus: focus, onClose: { recordFocus = nil })
                } else if let query = transcripts.query, let found = transcripts.result(for: s), found.total > 0 {
                    // A session the transcript search found: what was said, with its timeline one click away.
                    VStack(alignment: .leading, spacing: 0) {
                        Picker("Show", selection: $detailPane) {
                            ForEach(DetailPane.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                        .pageGutter().padding(.top, 10)
                        .accessibilityLabel("Show this session’s passages or its timeline")
                        switch detailPane {
                        case .passages:
                            SessionPassagesPane(session: s, query: query, result: transcripts.passages(for: s), total: found.total,
                                                unreadable: transcripts.rereadFailure(for: s), onClose: { selection = nil })
                                // Only a session the overall cap took its passages from has anything to read again —
                                // and it may become one after it was selected, when the question changes under it, or
                                // need reading again when its transcript grows.
                                .task(id: "\(s.id)|\(s.searchBytes)|\(s.searchRevision ?? "")|\(query.text)|\(query.includeTools)|\(found.passagesReleased)") {
                                    transcripts.rereadPassages(for: s)
                                }
                                // One pane per session, as the timeline's is: passage ids start at 0 for every session, so
                                // the next one found reused this one's scroll view and opened scrolled to where it was left.
                                .id(s.id)
                        case .timeline:
                            SessionTimelinePane(session: s, onClose: { selection = nil })
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    SessionTimelinePane(session: s, onClose: { selection = nil })
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                }
            }
        }
        // A scripted run may name a session to open, so the pane's own build time can be measured on the
        // shipped build rather than in a test bundle. Nothing happens without the argument.
        .task(id: model.isRefreshing) {
            guard model.lastRefresh != nil, !model.isRefreshing,
                  selection == nil, let wanted = Snapshotter.launchSession else { return }
            selection = Self.launchSelection(wanted, in: model.sessions.sessions)
        }
        // The result is for the words it was asked: once the field says something else, it is over.
        .onChange(of: search) { _, typed in
            if let asked = transcripts.query, TranscriptSearch.Query.normalized(typed) != asked.text { endTranscriptSearch() }
        }
        .onChange(of: includeTools) { if transcripts.isActive { startTranscriptSearch() } }
        .task(id: rowKey) {
            let key = rowKey
            let input = SessionListPresentation.Input(key: key, snapshot: model.sessionState.snapshot, findings: transcripts.findings)
            await model.sessionList.prepare(key: key) { try SessionListPresentation.build(input) }
            guard !Task.isCancelled, key == rowKey else { return }
            consumeNavigation()
            if transcripts.isActive, searchedScope != scopeKey {
                searchedScope = scopeKey
                transcripts.rescope(searchScope.sessions)
            }
            reconcileSelection()
        }
        // What the person chose to show, and nothing else of the layout: see `SessionColumnChoices`. SwiftUI reports a
        // change on every layout pass, widths and all; only a different choice of columns is written.
        .onChange(of: columnCustomization) { _, now in
            let choices = SessionColumnChoices.encode(now)
            if choices != columnChoices { columnChoices = choices }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                // Local to this screen, so it is not in the ⌘K palette with the chords that move between
                // sections. ⌥⌘I is free: the app binds ⌘1–⌘7, ⌘K, ⌘R, ⌘F, ⌥⌘← and Escape.
                Toggle(isOn: $showInspector) { Label("Details", systemImage: "sidebar.trailing") }
                    .keyboardShortcut("i", modifiers: [.option, .command])
                    .help("Session ID, models, tokens and tools (⌥⌘I)")
            }
        }
        .onAppear {
            // Before the table's first frame: the columns the person chose, not the defaults and then those.
            columnCustomization = SessionColumnChoices.decode(columnChoices)
            if !openedSearching, !initialSearch.isEmpty { search = initialSearch }
            navigationRevision = model.sessionNavigationRevision
            selectionScope = projectFilter
            reconcileSelection()
            if opensSearchingTranscripts, !openedSearching {
                openedSearching = true
                startTranscriptSearch()
            }
        }
        .onChange(of: model.sessionNavigationRevision) { consumeNavigation() }
        // A block's records belong to one session: selecting another lets them go.
        .onChange(of: selection) { _, id in
            selectionScope = projectFilter
            if let focus = recordFocus, focus.sessionID != id { recordFocus = nil }
            transcripts.cancelReread(except: id)
            model.cancelSessionDetails(except: id)
        }
        .onDisappear { endTranscriptSearch(); model.cancelSessionDetails() }
        // File ▸ Reveal in Finder (⌥⌘R) and Edit ▸ Copy Path (⌥⌘C) act on the selected session's own file.
        .focusedSceneValue(\.finderSelection, selection.flatMap { model.sessions.record(id: $0) }.flatMap(DiskLocation.transcript(of:)))
        .herdwayInspector(isPresented: $showInspector) {
            Group {
                if let id = selection, let s = model.sessions.record(id: id) {
                    SessionInspector(session: s, onShowRecords: { focus in recordFocus = focus; selection = focus.sessionID })
                }
                else { EmptyHint(title: "No session selected", detail: "Select a row to see its ids, models, tokens and tools.", symbol: "sidebar.trailing") }
            }
            .takingOfferedSpace()
            .inspectorColumnWidth(min: 340, ideal: 420, max: 600)
        }
    }

    private func consumeNavigation() {
        guard navigationRevision != model.sessionNavigationRevision else { return }
        navigationRevision = model.sessionNavigationRevision
        selectionScope = projectFilter
        endTranscriptSearch()
        recordFocus = nil
        showInspector = false
    }

    private func reconcileSelection() {
        guard !preparingRows else { return }
        if let selection, !Self.keepsSelection(selection, rows: rows,
                                               searchScope: transcripts.isActive ? searchScope.sessions : nil,
                                               findings: transcripts.findings) {
            if selectionScope == projectFilter, let session = model.sessions.record(id: selection), !projectFilter.contains(session) {
                // No Undo on this one: left set, the toast offered to undo whichever fix was applied last.
                model.noticeRecordID = nil
                model.actionNotice = "“\(RecentSessions.title(session))” is now in \(session.projectLabel). Find it in All conversations."
            }
            self.selection = nil
        }
    }

    // MARK: Search inside transcripts (T83)

    /// What the field holds as a question, or nil while it holds too little to ask.
    private var typedQuery: TranscriptSearch.Query? { TranscriptSearch.Query(search, includeTools: includeTools) }

    /// Reads the transcripts of the listed sessions for what is in the field. A session selected before is let
    /// go: the pane under the table is about a row, and the rows are about to change.
    private func startTranscriptSearch() {
        guard let query = typedQuery else { return }
        if transcripts.query?.text != query.text { selection = nil }
        detailPane = .passages
        searchedScope = preparingRows ? nil : scopeKey
        transcripts.start(query, scope: preparingRows ? [] : searchScope.sessions)
    }

    /// Back to the table as it was: the field's text filters titles again.
    private func endTranscriptSearch() {
        searchedScope = nil
        transcripts.close()
    }

    /// The numbers the strip states, for the sessions listed now.
    private var transcriptSummary: TranscriptSearch.Summary { presented.summary }

    // MARK: The day filter (T77)

    /// The calendar is drawn once the index has answered with something to place on it.
    private var showsCalendar: Bool {
        !model.activity.isEmpty && model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) == .value
    }

    /// A click on the day already chosen lists every day again; any other day replaces it.
    private func toggleDay(_ day: Date) {
        let same = dayFilter.map { model.activity.calendar.isDate($0, inSameDayAs: day) } ?? false
        setDay(same ? nil : day)
    }

    /// Cuts the table to `day`, or lists every day for nil. A session selected on another day is let go, so the
    /// timeline under the table never describes a row the table no longer shows.
    private func setDay(_ day: Date?) {
        dayFilter = day.map { model.activity.calendar.startOfDay(for: $0) }
        guard let interval = dayInterval, let id = selection, let record = model.sessions.record(id: id) else { return }
        let onThatDay = ComparableTotals.anchor(record).map { $0 >= interval.start && $0 < interval.end } ?? false
        if !onThatDay { selection = nil }
    }

    /// How many sessions each chip would list under the other filters — the agent, the project, the day, the exact list —
    /// counted as the table counts with spawned runs folded into their sessions.
    private var chipCounts: [SessionChip: Int] { presented.chips }

    /// The count each chip shows: the sessions it would list, which the exact list the table is cut to (`listed`, with the
    /// runs its sessions spawned) bounds as it bounds the rows. Left out, a chip opened on the Doctor's "Open those
    /// sessions" counted every session it matched, and chosen, listed only the ones on that list.
    nonisolated static func chipCounts(_ records: [SessionRecord], agent: AgentKind?, project: String? = nil, day: DateInterval?,
                                       listed: Set<String>?, matches: [SessionChip: Set<String>], search: String = "", scope: SessionProjectScope? = nil) -> [SessionChip: Int] {
        var out = Dictionary(uniqueKeysWithValues: SessionChip.allCases.map { ($0, 0) })
        let candidates = rowSet(records, search: search, agent: agent, hideChildRuns: true, showEmpty: true,
                                sortOrder: [], day: day, project: project, allowed: listed, scope: scope).rows
        for record in candidates {
            if Task.isCancelled { return [:] }
            for chip in SessionChip.allCases where matches[chip]?.contains(record.id) == true { out[chip, default: 0] += 1 }
        }
        return out
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            SessionSearchField(text: $model.sessionQuery.search, canSearch: typedQuery != nil, hint: searchHint, onSearch: startTranscriptSearch)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    scopeControls
                    Spacer(minLength: 4)
                    tableControls
                }
                FlowRow(spacing: 8, rowSpacing: 6) {
                    scopeControls
                    tableControls
                }
            }
            // The issue filters get the full width. Opening the inspector can leave less than a single row.
            ViewThatFits(in: .horizontal) {
                issueFilters(compact: false)
                issueFilters(compact: true)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        issueFilters(compact: true)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: chip, initial: true) { _, selected in
                        if let selected { proxy.scrollTo(selected.id, anchor: .center) }
                    }
                }
            }
        }
        .pageGutter()
        .padding(.top, 12).padding(.bottom, 8)
    }

    @ViewBuilder private var scopeControls: some View {
        SessionProjectPicker(options: projectOptions, selection: $model.sessionQuery.project,
                             noProjectCount: model.noProjectConversationCount, unknownCount: model.unknownProjectConversationCount)
            .frame(maxWidth: 200, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
        if projectFilter != .all {
            Button("Clear scope") { projectFilter = .all }
                .buttonStyle(.inlineLink).font(.caption).fixedSize()
        }
        Picker("Agent", selection: $model.sessionQuery.agent) {
            Text("All agents").tag(AgentKind?.none)
            ForEach(filterAgents) { kind in
                Text(kind.displayName).tag(AgentKind?.some(kind))
            }
        }
        .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
        .accessibilityLabel("Agent")
        if showsCalendar {
            SessionDayFilter(calendar: model.activity, day: dayFilter) { toggleDay($0) }
        }
    }

    /// A historical session can outlive the corresponding installation.
    private var filterAgents: [AgentKind] {
        let installed = model.installedAgents.map(\.kind)
        return AgentKind.allCases.filter {
            $0 == agentFilter || installed.contains($0) || model.tally(for: $0).records > 0
        }
    }

    @ViewBuilder private var tableControls: some View {
        Toggle("Hide spawned runs", isOn: $model.sessionQuery.hideChildRuns)
            .toggleStyle(.checkbox).controlSize(.small).fixedSize()
            .help("Include spawned usage in the parent session or list each run separately")
        SessionColumnsMenu(
            customization: $columnCustomization,
            availableColumns: SessionColumn.optional.filter { col in
                (col != .project || projectFilter == .all) &&
                (col != .cost || model.preferences.showEstimatedCosts)
            }
        )
    }

    private func issueFilters(compact: Bool) -> some View {
        SessionChipBar(selection: $model.sessionQuery.chip, counts: chipCounts,
                       compact: compact, countsReady: model.sessionList.entry != nil)
    }

    /// Said in the field, and only when it changes what Return does: the placeholder says what the two search modes
    /// are, so the line under the field that repeated it on every visit is gone.
    private var searchHint: String? {
        let count = TranscriptSearch.Query.normalized(search).count
        if count > TranscriptSearch.maximumQueryLength { return "Use up to \(TranscriptSearch.maximumQueryLength) characters to search conversations" }
        if count > 0 && count < TranscriptSearch.minimumQueryLength { return "Type at least \(TranscriptSearch.minimumQueryLength) characters to search conversations" }
        return nil
    }

    /// The pane above the details holds the search, the filters, the status line, the table's header and four rows
    /// at least: 180 pt kept the controls and left the table one row, under a pane that was opened to read about it.
    static let topMinimum: CGFloat = 260

    private func visible(_ column: SessionColumn) -> Bool { column.isVisible(in: columnCustomization) }

    private var sessionTable: some View {
        Table(rows, selection: $model.sessionSelection, sortOrder: $model.sessionQuery.sortOrder, columnCustomization: $columnCustomization) {
            // The widths are set for the narrowest window: `Table` lays its columns out at their ideal widths and only
            // shrinks them when the window is resized later, so ideals that add up to more than a 1,040 pt window's pane
            // opened the table wider than its pane, scroller and all. The numbers are fixed, Project and Started stop
            // growing at a width their words need, and Title takes everything else.
            TableColumn("Title", value: \.title) { (s: SessionRecord) in
                titleCell(s)
                    .modifier(SessionRowPreparation(session: s))
            }
                .width(min: 150, ideal: 170)
                .customizationID(SessionColumn.title.id)
                .disabledCustomizationBehavior(.visibility)
            // Sorted by the name it prints, not the path behind it: by path, `~/code/zed-app` came before
            // `~/work/atlas-web`, and a click on Project gave an order the column's own text did not explain.
            // Only when the table lists more than one project: scoped, every row would say the same name.
            if projectFilter == .all {
                TableColumn("Project", value: \.projectLabel) { (s: SessionRecord) in
                    Text(s.projectLabel).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).help(s.associatedProjectPath.map(FS.abbreviate) ?? s.projectLabel)
                }
                .width(min: 64, ideal: 86, max: 180)
                .customizationID(SessionColumn.project.id)
            }
            TableColumn("Agent") { (s: SessionRecord) in AgentBadge(agent: s.agent) }
                .width(AgentBadge.columnWidth)
                .customizationID(SessionColumn.agent.id)
            // "Today, 4:02 AM" rather than "Sep 19, 2026 at 4:02 AM": the year and the month were most of the
            // column and said nothing a sorted list does not, and the title beside it was truncated for them. The
            // full date is on the hover.
            TableColumn("Started", value: \.startedAt, comparator: OptionalDateComparator()) { (s: SessionRecord) in
                Text(Format.shortDate(s.startedAt)).font(.callout).help(Format.date(s.startedAt))
            }
            .width(min: 92, ideal: 108, max: 150)
            .customizationID(SessionColumn.started.id)
            Group {
                TableColumn("Duration") { (s: SessionRecord) in Text(durationText(s)).font(.callout.monospacedDigit()) }
                    .width(60)
                    .alignment(.numeric)
                    .customizationID(SessionColumn.duration.id)
                // How the session's turns ended when one did not simply finish (T89): empty for a healthy history.
                // Hidden by default; the title cell carries the same word while it is.
                TableColumn("Ended") { (s: SessionRecord) in EndedCell(session: s) }
                    .width(min: 70, ideal: 104)
                    .customizationID(SessionColumn.ended.id)
                    .defaultVisibility(.hidden)
            }
            Group {
                // How many files its edit tools changed (HANDOFF_PLAN T98), sorted by the count the cell shows.
                TableColumn("Files", value: \.filesChanged, comparator: OptionalIntComparator()) { (s: SessionRecord) in
                    FilesCell(session: s, inTree: showsTotals)
                }
                .width(min: 40, ideal: 50)
                .alignment(.numeric)
                .customizationID(SessionColumn.files.id)
                .defaultVisibility(.hidden)
                TableColumn("Turns", value: \.turns) { (s: SessionRecord) in
                    // "—" where nobody counted them: a rollout read from its tail, an agent whose reader has no turn
                    // count. The same cell used to print 0 for a session beside 180M cache-read tokens.
                    Text(s.turnsText).font(.callout.monospacedDigit())
                        .help(s.turnsAreCounted ? "Model turns in this session"
                              : "Herdway did not read this transcript to the end, so it does not know how many turns it held.")
                }
                .width(min: 44, ideal: 54)
                .alignment(.numeric)
                .customizationID(SessionColumn.turns.id)
                .defaultVisibility(.hidden)
            }
            TableColumn(showsTotals ? "Tokens ⊕" : "Tokens", value: \.usage.total) { (s: SessionRecord) in
                tokensCell(s)
            }
            .width(76)
            .alignment(.numeric)
            .customizationID(SessionColumn.tokens.id)
            TableColumn("Output", value: \.usage.output) { (s: SessionRecord) in
                if s.effectiveUsageAvailability.has(.output) {
                    Text(Format.tokens(s.usage.output)).font(.callout.monospacedDigit())
                } else {
                    Text("—").font(.callout).foregroundStyle(.secondary)
                        .help("\(s.agent.displayName) did not record output tokens for this session.")
                }
            }
            .width(min: 60, ideal: 80)
            .alignment(.numeric)
            .customizationID(SessionColumn.output.id)
            .defaultVisibility(.hidden)
            Group {
                TableColumn("Ctx first") { (s: SessionRecord) in optionalTokenCell(s.firstTurnContextTokens) }
                    .width(min: 56, ideal: 68)
                    .alignment(.numeric)
                    .customizationID(SessionColumn.contextFirst.id)
                    .defaultVisibility(.hidden)
                TableColumn("Ctx last") { (s: SessionRecord) in optionalTokenCell(s.lastContextTokens) }
                    .width(min: 56, ideal: 68)
                    .alignment(.numeric)
                    .customizationID(SessionColumn.contextLast.id)
                    .defaultVisibility(.hidden)
                // The level this session's requests actually ran at, not the one its agent's settings file
                // asks for. `settings.json` here asks for xhigh; 76 % of these sessions' requests ran at max.
                TableColumn("Effort") { (s: SessionRecord) in effortCell(s) }
                    .width(min: 56, ideal: 70)
                    .customizationID(SessionColumn.effort.id)
                    .defaultVisibility(.hidden)
            }
            // Off with the setting that hides estimated costs: a column of dots said nothing.
            if model.preferences.showEstimatedCosts {
                TableColumn(showsTotals ? "Cost ⊕" : "Cost", value: \.costEstimate, comparator: OptionalDoubleComparator()) { (s: SessionRecord) in
                    costCell(s)
                }
                .width(66)
                .alignment(.numeric)
                .customizationID(SessionColumn.cost.id)
            }
        }
        // The row that was right-clicked, which need not be the one selected: its transcript, then its project.
        .contextMenu(forSelectionType: SessionRecord.ID.self) { ids in
            if let id = ids.first, let session = model.sessions.record(id: id) {
                SessionRowMenu(session: session)
            }
        }
        // A chip can replace a handful of rows with the entire history. SwiftUI's native row diff
        // stalls in NSTableView.endUpdates while recycling hosted cells on that transition. Start
        // a fresh table for the new chip; selection and sort order remain in the bindings above.
        .id(model.sessionList.entry?.key.query.chip)
        // A short result list ends at its last row; a longer one scrolls in the pane. The selected row stays in view
        // when the details pane opens under it.
        .tableFitsContent(rows: rows.count, estimatedRowHeight: 26, keepsSelectionVisible: true)
        .tableGutter()
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func titleCell(_ s: SessionRecord) -> some View {
        HStack(spacing: 4) {
            if s.isChild { Image(systemName: "arrow.turn.down.right").font(.caption2).foregroundStyle(.secondary) }
            let title = RecentSessions.title(s)
            Text(title).font(.body.weight(.medium)).lineLimit(1).help(title)
            if s.childCount > 0 { Text("+\(s.childCount)↳").font(.caption).foregroundStyle(.secondary).help(Format.count(s.childCount, "spawned run")) }
            // How the session ended, while the Ended column that says it is hidden.
            if !visible(.ended) { EndedBadge(session: s) }
            // How many passages the transcript search found here — the reason this row is listed.
            if transcripts.isActive, let found = transcripts.result(for: s), found.total > 0 {
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    Image(systemName: "text.quote").font(.system(size: 8, weight: .bold)).accessibilityHidden(true)
                    Text(TranscriptSearchCopy.rowBadge(found.total)).font(.caption.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(HerdwayTheme.accentText)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(HerdwayTheme.accent.opacity(0.14), in: Capsule())
                .help(TranscriptSearchCopy.rowBadgeHelp(found.total))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(TranscriptSearchCopy.rowBadgeHelp(found.total))
            }
        }
    }
    private func durationText(_ s: SessionRecord) -> String { s.durationSeconds.map(Format.duration) ?? "—" }

    /// What the effort cell says about where its level came from.
    ///
    /// A Claude request and a Codex turn are different units — one Codex turn contains several API requests —
    /// so the sentence names the one this record was counted in. A thread-wide level says how the thread was
    /// configured rather than how many turns ran at it, and it reaches Herdway two ways: `thread_settings_applied`
    /// inside a full parse, or `threads.reasoning_effort` for a rollout read from the tail. Only the second
    /// means a file went unread, and keying the sentence on the flag alone told the reader otherwise.
    static func effortHelp(_ s: SessionRecord, dominant: String) -> String {
        let unit = s.agent == .codex ? "turn" : "request"
        guard s.effortIsThreadWide else {
            return s.effortLabel.map { "\($0) · \(s.effortRequests) \(unit)\(s.effortRequests == 1 ? "" : "s") recorded a level" } ?? ""
        }
        return s.transcriptFullyParsed
            ? "\(dominant) — the level \(s.agent.displayName) recorded when this thread's settings were applied. None of its \(unit)s recorded one of its own, so this is a setting rather than a count."
            : "\(dominant) — the level \(s.agent.displayName) records for the thread itself. Herdway read this rollout from the tail only, so its \(unit)s were not read individually."
    }

    @ViewBuilder private func effortCell(_ s: SessionRecord) -> some View {
        if let dominant = s.dominantEffort {
            Text(s.effortIsMixed ? "mixed" : dominant)
                .font(.callout.monospaced())
                .foregroundStyle(s.effortIsMixed ? Color.caution : (s.effortIsThreadWide ? Color.secondary : Color.primary))
                .help(Self.effortHelp(s, dominant: dominant))
        } else {
            Text("—").font(.callout).foregroundStyle(.secondary)
                .help(s.agent == .cursor
                      ? "Cursor conversation history provides no reasoning-effort level Herdway can read."
                      : s.transcriptFullyParsed
                      ? "\(s.agent.displayName) recorded no reasoning-effort level for this session."
                      : "Herdway read this transcript from the tail only, so it carries no level either way.")
        }
    }
    private func optionalTokenCell(_ n: Int?) -> some View {
        Text(n.map(Format.tokens) ?? "—").font(.callout.monospacedDigit()).foregroundStyle(n == nil ? Color.secondary : Color.primary)
    }

    /// The row's tokens: its whole subtree's with spawned runs folded in, its own otherwise. A record with no counter is
    /// "—" with the reason on the hover, where "not recorded" sat in a column of numbers.
    @ViewBuilder private func tokensCell(_ s: SessionRecord) -> some View {
        let recorded = showsTotals ? s.hasRecordedUsageWithChildren : s.hasRecordedUsage
        let help = s.childCount > 0
            ? "\(s.usageTotalText) own + \(Format.tokens(s.childUsage.total)) recorded from \(Format.count(s.childCount, "spawned run")); \(s.childUsageUnrecorded) unrecorded, \(s.childUsagePartial) partial"
            : "Token usage \(s.usageIsComplete ? "recorded" : "incomplete") for this session"
        if !recorded {
            Text("—").font(.callout).foregroundStyle(.secondary)
                .help("\(s.agent.displayName) recorded no token counts for this session.")
        } else {
            // "+" where the figure is short of the real total — a partial counter, an unrecorded run — as the Cost
            // column writes a lower bound; the words "(partial)" and "(recorded subset)" are on the hover.
            let lowerBound = showsTotals ? s.usageWithChildrenIsSubset : s.usageTotalIsPartial
            Text(Format.tokens(showsTotals ? s.usageWithChildren.total : s.usage.total) + (lowerBound ? "+" : ""))
                .font(.callout.monospacedDigit())
                .foregroundStyle(showsTotals && s.childCount > 0 ? HerdwayTheme.accentText : Color.primary)
                .help((lowerBound ? (showsTotals ? s.usageWithChildrenText : s.usageTotalText) + ". " : "") + help)
        }
    }

    /// Only the totalling mode shows the agent's own published number, so only it may claim to — in the green the
    /// status line's legend names. "—" is a session no price covers.
    @ViewBuilder private func costCell(_ s: SessionRecord) -> some View {
        let usesVendor = showsTotals && s.costSource == .vendor
        let cost = showsTotals ? s.bestCost : s.costEstimate
        if let cost {
            Text(Format.usd(cost) + (showsTotals && s.costSource == .lowerBound ? "+" : ""))
                .font(.callout.monospacedDigit())
                .foregroundStyle(usesVendor ? Color.positive : Color.primary)
                .help(showsTotals ? s.costSourceNote
                                  : "this session's own usage at public API rates; the runs it spawned are rows of their own")
        } else {
            Text("—").font(.callout).foregroundStyle(.secondary)
                .help("No public price covers this session's model, so Herdway has no estimate.")
        }
    }

    /// What the table is cut to, and the status line under the filters.
    ///
    /// The status line's coverage detail is a popover, but its quiet line still asserts that the agents it names
    /// indexed nothing, so it may only be drawn once the session phase has produced a value — the same gate, for the
    /// same reason, as the Overview’s agent strip.
    private var header: some View {
        let strip = SessionCoverageCopy.strip(coverage: model.sessions.coverage, history: model.historyCoverage)
        let set = rowSet
        return VStack(alignment: .leading, spacing: 8) {
            // The day the table is cut to, the way out of it and what the day held — above the status line whose
            // "shown" count it changes.
            if let route = model.sessionQuery.routeLabel {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(route).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Button("Clear") { model.sessionQuery = SessionQuery() }
                        .buttonStyle(.inlineLink)
                        .accessibilityLabel("Clear Sessions preset from " + (model.sessionQuery.source ?? "another screen"))
                }
                .accessibilityElement(children: .contain)
            }
            if let day = dayFilter {
                ActivityDayChip(day: day, calendar: model.activity) { setDay(nil) }
            }
            if let exact {
                ExactListChip(label: exact.label, count: exact.ids.count) { self.exact = nil }
            }
            // Progress, results and coverage for the explicitly requested conversation search.
            if let query = transcripts.query {
                TranscriptSearchStrip(query: query, phase: transcripts.phase,
                                      summary: transcripts.isActive ? transcriptSummary : TranscriptSearch.Summary(),
                                      listed: searchScope.sessions.count, includeTools: $includeTools,
                                      limits: transcripts.limits,
                                      onSearch: startTranscriptSearch, onStop: transcripts.stop,
                                      onResume: transcripts.resume, onClose: endTranscriptSearch)
            }
            SessionStatusLine(
                strip: strip,
                // Once the phase has answered, whatever it answered. `== .value` also hid the line when the answer
                // was that every agent's records are older than the window — the one case it is the only explanation for.
                showsQuiet: model.state(.sessions, hasValue: !strip.agents.isEmpty) != .scanning,
                windowLine: preparingRows ? (model.sessionList.entry == nil ? "Preparing sessions…" : "Updating sessions… Previous results remain available.")
                    : SessionCoverageCopy.windowLine(requestedDays: model.historyCoverage.requestedDays,
                                                    shown: set.rows.count, totalling: showsTotals),
                emptyFold: .init(count: set.folded, showing: showEmpty),
                onToggleEmpty: { showEmpty.toggle() },
                showsCostLegend: model.preferences.showEstimatedCosts && visible(.cost),
                vendorTotals: showsTotals)
        }
        .pageGutter()
        .padding(.bottom, 8)
    }
}

/// One agent’s line in the Sessions coverage strip.
struct SessionCoverageLine: Identifiable, Sendable, Equatable {
    let agent: AgentKind
    var id: AgentKind { agent }
    /// "345 indexed · 30 d on disk · +1,388 spawned": the three numbers, and nothing that needs a clause.
    let text: String
    let errors: Int
    /// The sentences that used to wrap the strip.
    let help: String
}

struct SessionCoverageStrip: Sendable, Equatable {
    let agents: [SessionCoverageLine]
    /// "Ge, Oc, Cp: nothing in the window", or nil when every agent with a store has records inside it or could not
    /// be read in full — which that agent's own line says instead.
    let quiet: String?
    let quietHelp: String
}

/// The coverage strip’s copy: one line per agent that has records or whose store could not be read in full, one line
/// for the rest.
///
/// Six chips of up to six phrases each, in an `HStack` that squeezes rather than truncates them. At the
/// 1040 pt the window can be resized to, Copilot’s "45 sessions in the store, none inside the last 90 days"
/// wrapped on its own, and the strip stood as tall as six lines over the table it introduces. Three of the
/// five agents with a store here indexed nothing from it, so they are named once, together; the two that did
/// get one line each; and every clause that used to wrap is on the hover.
///
/// Pure and separate from the view, like `AgentStripCopy`, so the wording and the line count can be asserted.
enum SessionCoverageCopy {
    static func strip(coverage: [AgentKind: SessionCoverage], history: HistoryCoverage) -> SessionCoverageStrip {
        var lines: [SessionCoverageLine] = []
        var quiet: [AgentKind] = []
        var quietHelp: [String] = []
        for agent in AgentKind.allCases {
            guard let c = coverage[agent] else { continue }
            let depth = history.agents.first { $0.agent == agent }
            // `detail` already carries the retention clause and the outside-window count; the note is folded
            // into it only for an agent with no records, so it is added here when it is not already there.
            var sentences: [String] = []
            if let d = depth?.detail, !d.isEmpty { sentences.append(d) }
            if let n = c.note, !n.isEmpty, !sentences.contains(where: { $0.contains(n) }) { sentences.append(n) }
            if c.errors > 0 { sentences.append("\(c.errors) file\(c.errors == 1 ? "" : "s") could not be read.") }
            let help = sentences.joined(separator: " ")
            guard c.filesIndexed > 0 || c.childFilesIndexed > 0 else {
                // "Nothing in the window" is a claim about the store, and only a store read in full can make it. One
                // Herdway could not read — or list, or read every file of — is in the Overview's "may be incomplete"
                // warning, and here it was named with the agents that simply had nothing: a Copilot CLI database that
                // refused its read came out as "Cp: nothing in the window". Its own line says which read fell short.
                if let gap = readGap(c) {
                    lines.append(SessionCoverageLine(agent: agent, text: "0 indexed · \(gap)", errors: c.errors, help: help))
                    continue
                }
                quiet.append(agent)
                quietHelp.append("\(agent.displayName): \(help.isEmpty ? "nothing inside the window." : help)")
                continue
            }
            // "345 indexed" counts files inside the window; the depth beside it is the whole store and is
            // deliberately not bounded by it — Codex covers the 90 days asked for out of 355 on disk. Without
            // the noun the two read as one number, which is why "on disk" survived the shortening.
            var parts = ["\(c.filesIndexed.formatted()) indexed"]
            if let days = depth?.storeDepthDays { parts.append("\(days) d on disk") }
            else if depth != nil { parts.append("no dates") }
            if c.childFilesIndexed > 0 { parts.append("+\(c.childFilesIndexed.formatted()) spawned") }
            lines.append(SessionCoverageLine(agent: agent, text: parts.joined(separator: " · "),
                                             errors: c.errors, help: help))
        }
        return SessionCoverageStrip(agents: lines,
                                    quiet: quiet.isEmpty ? nil : quiet.map(\.compactLabel).joined(separator: ", ") + ": nothing in the window",
                                    quietHelp: quietHelp.joined(separator: "\n"))
    }

    /// What kept an agent's store from being read in full, in the strip's few words, or nil when nothing did
    /// (`SessionCoverage.readShortfall`, which the Overview's coverage rows say too). The line's chip prints the
    /// error count beside it.
    static func readGap(_ c: SessionCoverage) -> String? { c.readShortfall }

    /// "Window asked for: last 90 days · 994 shown · ⊕ includes spawned runs".
    static func windowLine(requestedDays: Int, shown: Int, totalling: Bool) -> String {
        "Window asked for: last \(requestedDays) days · \(shown.formatted()) shown"
            + (totalling ? " · ⊕ includes spawned runs" : " · own usage per row")
    }

    /// The folded runs, as one clickable phrase beside that line: "· 21 empty", "· 21 empty shown".
    ///
    /// The count is unconditional — the fold hides rows, and a hidden row nothing counts is a dropped row.
    static func emptyChip(_ count: Int, showing: Bool) -> String {
        "· \(count.formatted()) empty" + (showing ? " shown" : "")
    }

    /// What an empty run is, and what clicking does. One sentence each, because the chip is two words.
    static func emptyChipHelp(_ count: Int, showing: Bool) -> String {
        emptyRunHelp + " " + (showing ? "Click to fold \(count == 1 ? "it" : "them") back out of the table."
                                      : "Click to show \(count == 1 ? "it" : "them").")
    }

    /// Said once, by both the chip and the hint the table draws when every match is one of these.
    static let emptyRunHelp =
        "A run the agent opened and never used: no model, no tokens, no turn, nothing spawned. Transcripts Herdway read only from the tail are never counted here — an unread file is not an empty session."

    /// The chip without its leading separator, so a screen reader is not read a middle dot.
    static func emptyChipAccessibility(_ count: Int, showing: Bool) -> String {
        "\(Format.count(count, "empty run")) \(showing ? "shown" : "hidden")"
    }

    static func allMatchesEmptyTitle(_ count: Int) -> String {
        "\(Format.count(count, "empty run")), and nothing else"
    }
}

struct OptionalDateComparator: SortComparator {
    var order: SortOrder = .forward
    func compare(_ lhs: Date?, _ rhs: Date?) -> ComparisonResult {
        let l = lhs ?? .distantPast, r = rhs ?? .distantPast
        let res: ComparisonResult = l < r ? .orderedAscending : l > r ? .orderedDescending : .orderedSame
        return order == .forward ? res : res.reversed
    }
}
/// A count that may not have been made: nil sorts below every count, as "—" reads.
struct OptionalIntComparator: SortComparator {
    var order: SortOrder = .forward
    func compare(_ lhs: Int?, _ rhs: Int?) -> ComparisonResult {
        let l = lhs ?? -1, r = rhs ?? -1
        if l == r { return .orderedSame }
        return (l < r) == (order == .forward) ? .orderedAscending : .orderedDescending
    }
}

struct OptionalDoubleComparator: SortComparator {
    var order: SortOrder = .forward
    func compare(_ lhs: Double?, _ rhs: Double?) -> ComparisonResult {
        let l = lhs ?? -1, r = rhs ?? -1
        let res: ComparisonResult = l < r ? .orderedAscending : l > r ? .orderedDescending : .orderedSame
        return order == .forward ? res : res.reversed
    }
}
extension ComparisonResult { var reversed: ComparisonResult { self == .orderedAscending ? .orderedDescending : self == .orderedDescending ? .orderedAscending : .orderedSame } }

struct SessionInspector: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    /// A block's "Show in conversation": the pane under the table shows the records it names.
    var onShowRecords: (RecordFocus) -> Void = { _ in }
    /// The agent's own words for this session's endings and commands, read from its transcript when the inspector
    /// shows it (RECORD_PLAN §3 rule 4: the index keeps where they are, never what they say).
    @State private var words: RecordWords?
    /// Most used first, then by name: the tallies below are dictionaries, and a count-only comparator leaves
    /// two equal entries in whatever order the dictionary's per-process hashing produced.
    static func byCount(_ a: (key: String, value: Int), _ b: (key: String, value: Int)) -> Bool {
        a.value != b.value ? a.value > b.value : a.key < b.key
    }

    /// What the Resume button puts on the pasteboard. The rule, and why the folder is quoted the way it is, lives in
    /// `SessionResume.line`, which the row's right-click menu uses as well.
    nonisolated static func resumeLine(projectPath: String, command: String) -> String {
        SessionResume.line(projectPath: projectPath, command: command)
    }

    /// The sentence under a session's cost.
    ///
    /// The second half is a fact about Claude Code's transcripts, not about the reader's Mac: it used to say
    /// "Measured on this Mac, 41%…" — one developer's figure, printed as a measurement of every Mac, and under
    /// a Codex session's cost as well, where it named a program that had not run.
    nonisolated static func costNote(for session: SessionRecord) -> String {
        // Claude Code's own `hasUnknownModelCost`: it could not price a model, so the total it recorded is partial (T95).
        let partial = session.vendorCostPartial == true && session.vendorCostUSD != nil ? " " + RecordCopy.vendorCostPartial : ""
        guard session.costSource == .lowerBound, session.agent == .claude else { return session.costSourceNote + partial }
        return session.costSourceNote + ". Claude Code writes a spawned run's output tokens to its transcript as a snapshot taken partway through the stream, and the small requests it makes on a cheaper model to no transcript at all, so what the transcripts add up to falls short of what Claude Code itself reports." + partial
    }

    var body: some View {
        Form {
            Section {
                Text(session.firstPrompt.isEmpty ? session.title : session.firstPrompt).font(.body).lineLimit(6).textSelection(.enabled)
                SessionResumeButton(session: session)
                SessionContinueButton(session: session)
                // Hand it on (HANDOFF_PLAN T101): the session's own words and records as a note for whatever runs next.
                HandoffNoteButton(session: session)
                LastReplyDisclosure(session: session)
            } header: {
                Text(RecentSessions.title(session)).font(.headline)
            }
            Section("Session details") {
                LabeledContent("Agent") { AgentBadge(agent: session.agent) }
                KeyValue("Session", session.sessionId, mono: true)
                KeyValue("Project", session.associatedProjectPath.map(FS.abbreviate) ?? session.projectLabel,
                         mono: session.associatedProjectPath != nil)
                if let issue = session.projectAssociation?.issue {
                    Text((session.projectAssociation?.isStale == true ? "Last known association · " : "") + issue)
                        .font(.caption).foregroundStyle(.secondary)
                }
                KeyValue("Working folder", session.projectPath.isEmpty ? "Not recorded" : FS.abbreviate(session.projectPath), mono: true)
                KeyValue("Started", Format.date(session.startedAt))
                KeyValue("Ended", Format.date(session.endedAt))
                if let d = session.durationSeconds { KeyValue("Duration", Format.duration(d)) }
                KeyValue("Models", session.models.map(Pricing.displayName).joined(separator: ", "))
                SessionRelationshipLinks(session: session)
                if SessionRelationships.parent(of: session) != nil {
                    if let t = session.agentType { KeyValue("Agent type", t + (session.spawnDepth.map { $0 > 1 ? " · depth \($0)" : "" } ?? "")) }
                    if let w = session.workflowRunId { KeyValue("Workflow run", w, mono: true) }
                }
                // Shown either way: "not recorded" is a fact about the record, and leaving the row out made
                // it look like a question nobody had asked.
                let unit = session.agent == .codex ? "turn" : "request"
                if let label = session.effortLabel {
                    KeyValue("Effort (as it ran)", label)
                    Text({
                        guard session.effortIsThreadWide else {
                            return "From the level \(session.agent.displayName) recorded on \(session.effortRequests) of this session's \(unit)s — not from a settings file, which is what it was asked for rather than what happened. The Switches section has both."
                        }
                        return session.transcriptFullyParsed
                            ? "The level \(session.agent.displayName) recorded when this thread's settings were applied. No \(unit) of it recorded one of its own, so this is one observation rather than a count. The Switches section has it beside what `config.toml` asks for."
                            : "The level \(session.agent.displayName) records for the thread itself. Herdway read this rollout from the tail only — rollouts past 14 days, and any above 60 MB — so it has no per-\(unit) tally. The Switches section has it beside what `config.toml` asks for."
                    }())
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    KeyValue("Effort (as it ran)", session.agent == .cursor ? "unavailable" : "not recorded")
                    Text(session.agent == .cursor
                         ? "Cursor conversation history provides no reasoning-effort level Herdway can read."
                         : session.transcriptFullyParsed
                         ? "\(session.agent.displayName) wrote no reasoning-effort level on this session's records. Herdway does not fill it in from a settings file, which would say what was asked for rather than what happened."
                         : "Herdway read this transcript from the tail only — \(session.agent.displayName) rollouts older than 14 days, and any above 60 MB — so it carries no level either way.")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let v = session.cliVersion { KeyValue("CLI version", v) }
                if let b = session.gitBranch { KeyValue("Branch", b) }
                if let s = session.source { KeyValue("Source", s) }
            }
            // Claude Code's own recap of what happened while the person was away (RECORD_PLAN T96): first, because it is
            // what someone coming back reads first. Read from the transcript when shown; nothing is kept.
            SessionRecapBlock(session: session)
            if let source = model.sessionState.snapshot.presentation.pickupSources[session.id] {
                SessionPickupView(session: session, source: source, selectSource: { model.openSession(id: source.id) }, onMark: { model.memoryDidSync() })
            }
            SessionMemoryView(session: session, memoryPath: model.memoryScopes[session.projectPath]?.path, client: model.projectMemoryClient, onExclusionChanged: { await model.memoryLabelsChanged() })
            Section("Tokens") {
                KeyValue("Turns / prompts", session.turnsAndPromptsText)
                KeyValue("Input", session.effectiveUsageAvailability.has(.input) ? Format.tokens(session.usage.input) : "not recorded")
                KeyValue("Cache read", session.effectiveUsageAvailability.has(.cacheRead) ? Format.tokens(session.usage.cacheRead) : "not recorded")
                KeyValue("Cache write", session.effectiveUsageAvailability.has(.cacheWrite)
                    ? Format.tokens(session.usage.cacheWrite) + (session.usage.cacheWrite1h > 0 ? " (\(Format.tokens(session.usage.cacheWrite1h)) at 1h)" : "")
                    : "not recorded")
                KeyValue("Output", session.effectiveUsageAvailability.has(.output)
                    ? Format.tokens(session.usage.output) + (session.usage.reasoning > 0 ? " (\(Format.tokens(session.usage.reasoning)) thinking)" : "")
                    : "not recorded")
                KeyValue("Total", session.usageTotalText + (RecordCopy.compactionPart(session).map { " " + $0 } ?? ""))
                if session.replayedTokens > 0 {
                    KeyValue("Replayed from parent", Format.tokens(session.replayedTokens) + " (billed to the parent thread, not counted here)")
                }
                if session.childCount > 0 {
                    KeyValue("Spawned runs", "\(session.childCount) · \(Format.tokens(session.childUsage.total)) recorded tokens"
                             + (session.childUsageUnrecorded + session.childUsagePartial > 0 ? " (\(session.childUsageUnrecorded) unrecorded, \(session.childUsagePartial) partial)" : "")
                             + (model.preferences.showEstimatedCosts ? " · \(session.childCost.map(Format.usd) ?? "n/a")" : ""))
                    KeyValue("Total with spawned runs", session.usageWithChildrenText)
                }
                if let w = session.contextWindow {
                    KeyValue("Context at start", session.firstTurnContextTokens.map { "\(Format.tokens($0)) (\(Format.percent(Double($0) / Double(w))))" } ?? "—")
                    KeyValue("Context at end", session.lastContextTokens.map { "\(Format.tokens($0)) (\(Format.percent(Double($0) / Double(w))))" } ?? "—")
                }
                // Every dollar figure sits behind the cost setting, as the table's column does: with costs hidden
                // in Settings this pane went on printing four of them for the very row the table hid.
                if !model.preferences.showEstimatedCosts {
                    KeyValue("Cost", "Hidden — cost display is off in Settings")
                } else if let vendor = session.vendorCostUSD {
                    KeyValue("Cost", Format.usd(vendor) + " — recorded by \(session.agent.shortName)")
                    KeyValue("Herdway's estimate", (session.costWithChildren.map(Format.usd) ?? "n/a")
                             // No percentage against a recorded $0: divided by a floor, $1.20 read "+1199900 %".
                             + (vendor > 0 ? session.costWithChildren.map { String(format: " (%+.0f %%)", (($0 / vendor) - 1) * 100) } ?? "" : ""))
                } else {
                    KeyValue("Cost (API rates)", session.costEstimate.map(Format.usd) ?? (session.effectiveUsageAvailability.hasAny ? FastModeCopy.unpricedLabel(session) : "n/a (token usage not recorded)"))
                    if session.childCount > 0 { KeyValue("Cost with spawned runs", session.costWithChildren.map(Format.usd) ?? "n/a (a spawned run used an unpriced model)") }
                }
                if let vu = session.vendorUsage {
                    KeyValue("Tokens (recorded)", "\(Format.tokens(vu.total)) · \(Format.tokens(vu.output)) output")
                }
                // The agent's own counts beside Herdway's (T95), each labelled as the agent's. Its line count sits in the
                // Changed block now, under the patches' own, so the two numbers never stand apart (HANDOFF_PLAN §4) —
                // and here only for a session with no such block to carry it.
                if (session.filesChanged ?? 0) == 0, (session.filesChangedInTree ?? 0) == 0, let lines = RecordCopy.linesChanged(session) {
                    KeyValue("Changed", lines)
                }
                if let searches = RecordCopy.webSearches(session) { KeyValue("Web searches", searches) }
                if model.preferences.showEstimatedCosts {
                    Text(Self.costNote(for: session))
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            // What the agent recorded about how the session went (RECORD_PLAN T89–T92), each block only when it has
            // something to say, under the usage it qualifies.
            EndedSection(session: session, words: words, room: { model.roomElsewhere(after: $0, agent: session.agent) }, onShow: onShowRecords)
            PromptsSection(session: session)
            CommandsSection(session: session, words: words, onShow: onShowRecords)
            ChangedSection(session: session, onShow: onShowRecords)
            LostTimeSection(session: session)
            RecordsNotReadSection(session: session)
            if !session.toolCalls.isEmpty {
                Section("Tools") {
                    // Count first, then the name. These are `[String: Int]` tallies, and a comparator on the
                    // count alone leaves two equally-used tools in the order the dictionary handed them over —
                    // which Swift seeds per process, so the list and the 25 it keeps were re-ordered by the
                    // next launch with nothing in the session having changed. Same rule as `ModelRanking`.
                    ForEach(session.toolCalls.sorted(by: Self.byCount).prefix(25), id: \.key) { k, v in
                        let imgs = session.toolResultImages[k] ?? 0
                        let tok = model.sessions.toolCalibration.tokens(chars: session.toolResultChars[k] ?? 0,
                                                                        results: session.toolResultCount[k] ?? 0, tool: k)
                            + (session.toolResultImageTokens[k] ?? 0)
                        HStack {
                            Text(k).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            Text("\(v)×").font(.caption.monospacedDigit())
                            if imgs > 0 { Text("\(imgs) img").font(.caption2).foregroundStyle(.violet) }
                            Text("≈\(Format.tokens(tok)) tok out").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 110, alignment: .trailing)
                        }
                    }
                }
            }
            if !session.skillsInvoked.isEmpty || !session.agentsSpawned.isEmpty || !session.commandsInvoked.isEmpty {
                Section("Skills, agents, commands") {
                    ForEach(session.skillsInvoked.sorted(by: Self.byCount), id: \.key) { k, v in KeyValue("skill \(k)", "\(v)×") }
                    ForEach(session.agentsSpawned.sorted(by: Self.byCount), id: \.key) { k, v in KeyValue("agent \(k)", "\(v)×") }
                    ForEach(session.commandsInvoked.sorted(by: Self.byCount), id: \.key) { k, v in KeyValue("/\(k)", "\(v)×") }
                }
            }
            Section("Files") {
                if !session.transcriptPath.hasPrefix("db:") { LabeledContent("Transcript") { PathLink(path: session.transcriptPath) }; KeyValue("Size", Format.bytes(session.transcriptBytes)) }
                // No file of its own: the database it is a row of, which is what Reveal selects for it.
                else if let store = DiskLocation.transcript(of: session) { LabeledContent("Stored in") { PathLink(path: store.path) } }
            }
        }
        .formStyle(.grouped)
        .task(id: RecordWords.ReadKey(session: session, positions: RecordWords.positions(for: session))) {
            let s = session, positions = RecordWords.positions(for: session)
            guard !positions.isEmpty else { words = RecordWords(); return }
            words = nil
            let loaded = await RecordWords.loadInBackground(s, positions: positions)
            guard !Task.isCancelled else { return }
            words = loaded
        }
    }
}

// MARK: - The session timeline pane (T3)

/// One row of the largest-inputs table: a file, or a tool whose results named none.
struct LargestInputRow: Identifiable, Hashable, Sendable {
    /// tool + path, so two tools that returned the same file stay two rows and neither is silently merged.
    var id: String
    /// What the Input column prints: the abbreviated path for a file, the tool's name otherwise.
    var label: String
    var path: String?
    var tokens: Int
    var reads: Int
    var sessions: Int
}

/// What the table shows for the whole window, and how much of it the rows are.
struct WindowInputs: Hashable, Sendable {
    var rows: [LargestInputRow] = []
    /// Distinct paths before the cap, and the sessions that read them.
    var files = 0
    var sessions = 0
}

/// The rows of the largest-inputs table, apart from the table.
///
/// A free function on an enum, not a `static func` on the `View`: one on a `View` inherits `@MainActor` and
/// a test calling it off the main queue traps in `dispatch_assert_queue`.
enum LargestInputs {
    /// The most rows either scope draws. This Mac's window holds 2,052 distinct read paths across 222 of its
    /// 321 sessions (median 10 per session, p90 26, max 65); a table of all of them is a second index rather
    /// than an answer about the largest, and the caption says how many there were.
    static let limit = 200

    /// This session's rows, from the split itself, so they add up to the chart's tool-result and image bands.
    ///
    /// Every tool result, not only the ones that name a file. Read is 22.6 % of tool-result characters on
    /// this Mac against Bash's 74.9 %, and in 166 of the 321 sessions it is 0 %: a table of files alone would
    /// have no row to explain the orange band with, and on half the sessions no rows at all.
    static func session(_ timeline: SessionTimeline) -> [LargestInputRow] {
        var totals: [String: LargestInputRow] = [:]
        for point in timeline.points {
            for part in point.parts where part.kind == .toolResult || part.kind == .image {
                let tool = part.label.isEmpty ? part.kind.label : part.label
                let key = tool + "|" + (part.path ?? "")
                var row = totals[key] ?? LargestInputRow(id: key, label: part.path.map(FS.abbreviate) ?? tool,
                                                         path: part.path, tokens: 0, reads: 0, sessions: 1)
                row.tokens += part.tokens
                // An image arrives on the result that carried it, so it is not a second read of the file.
                if part.kind == .toolResult { row.reads += 1 }
                totals[key] = row
            }
        }
        return ranked(Array(totals.values))
    }

    /// Every file the window's sessions read, from `SessionRecord.fileReads` — the question no parse of the
    /// one selected transcript can answer, which is why that field is indexed.
    ///
    /// Claude's own sessions only: `fileReads` is filled from the tools whose result is the file's content,
    /// and no other agent's records name one. Spawned runs are excluded so a file a session and its own
    /// sub-agents read is one session's reading, counted once.
    static func window(_ records: [SessionRecord], calibration: ToolTokenCalibration,
                       limit: Int = LargestInputs.limit) -> WindowInputs {
        var totals: [String: FileReadTally] = [:]
        var sessions: [String: Int] = [:]
        var sessionsWithReads = 0
        for record in records where record.agent == .claude && !record.isChild {
            if Task.isCancelled { return WindowInputs() }
            guard !record.fileReads.isEmpty else { continue }
            sessionsWithReads += 1
            for (path, tally) in record.fileReads {
                totals[path, default: FileReadTally()] += tally
                sessions[path, default: 0] += 1
            }
        }
        let rows = totals.map { path, tally in
            // Converted at the ratio measured for Read on the user's own transcripts. `fileReads` holds Read
            // and NotebookRead, and NotebookRead has too few pairs of its own to carry a ratio, so it would
            // fall back to the overall figure anyway.
            LargestInputRow(id: "Read|" + path, label: FS.abbreviate(path), path: path,
                            tokens: calibration.tokens(chars: tally.chars, results: tally.reads, tool: "Read") + tally.imageTokens,
                            reads: tally.reads, sessions: sessions[path] ?? 1)
        }
        return WindowInputs(rows: ranked(rows, limit: limit), files: totals.count, sessions: sessionsWithReads)
    }

    /// Largest first, ties by id so the order does not change between two identical scans.
    private static func ranked(_ rows: [LargestInputRow], limit: Int = LargestInputs.limit) -> [LargestInputRow] {
        Array(rows.sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.id < $1.id }.prefix(limit))
    }

    /// The share of the rows' tokens that named a file. The caption states it because the table's shape
    /// depends on it: on the median session here it is zero.
    static func fileShare(_ rows: [LargestInputRow]) -> Double {
        let total = rows.reduce(0) { $0 + $1.tokens }
        guard total > 0 else { return 0 }
        return Double(rows.filter { $0.path != nil }.reduce(0) { $0 + $1.tokens }) / Double(total)
    }
}

/// What the pane can draw for one session.
enum TimelinePaneState: Hashable {
    case chart
    /// One request: a context, and nothing between two of them to split.
    case singleRequest
    /// Nothing was read, and the sentence that says why rather than a claim about the session.
    case nothingRead(String)
}

/// The pane's own sentences, in one place and separate from the view, as `SessionCoverageCopy` is.
///
/// Pure and `nonisolated`, so what the header says can be asserted without a window.
enum TimelinePaneCopy {
    /// The 200 ms Release response target has only been measured on transcripts up to 1 MB. Keep larger
    /// files usable, but say why their pane may take longer rather than leaving a blank rectangle.
    static func loadingDetail(transcriptBytes: Int64, agent: AgentKind) -> String? {
        guard agent == .claude, transcriptBytes > 1_000_000 else { return nil }
        return "Reading a \(Format.bytes(transcriptBytes)) transcript. Larger timelines can take a few seconds."
    }

    /// The last field of the pane's `timeline` stamp: where the timeline came from and, for a build, why the disk
    /// had none — so a probe run can tell a reopen from a first open without guessing from the time.
    static func stampSource(_ resolution: TimelineStore.Resolution) -> String {
        guard resolution.source == .built else { return resolution.source.rawValue }
        let why: String
        switch resolution.miss {
        case nil: why = "nothing to key"
        case .absent?: why = "none kept"
        case .otherBuild?: why = "kept by another build"
        case .otherParser?: why = "kept by another parser"
        case .changed?: why = "file or inputs changed"
        case .unreadable?: why = "kept copy unreadable, set aside"
        case .hit?: why = "hit"
        }
        return "built (\(why))" + (resolution.key == nil ? ", not kept" : "")
    }

    static func state(_ timeline: SessionTimeline, agent: AgentKind) -> TimelinePaneState {
        if timeline.points.count >= 2 { return .chart }
        if timeline.points.count == 1 { return .singleRequest }
        if let reason = timeline.truncationReason { return .nothingRead(reason) }
        // Claude Code and Codex do write the counter; a file of theirs with none in it is a session that ended
        // before its first response — an empty run, an interrupt — and blaming the agent's format was untrue.
        if [.claude, .codex, .antigravity].contains(agent) {
            return .nothingRead("This session recorded no model \(agent == .codex ? "turn" : "request"), so there is no context to draw.")
        }
        return .nothingRead("\(agent.displayName) writes no per-request context counter Herdway can read.")
    }

    static let singleRequestDetail = singleRequestDetail(.claude)

    /// In the unit the header counts in: a Codex thread has turns (`requests`), and its pane said "one request".
    static func singleRequestDetail(_ agent: AgentKind) -> String {
        let unit = agent == .codex ? "turn" : "request"
        return "This session \(agent == .codex ? "ran" : "sent") one \(unit), so there is nothing between two of them to attribute. Its context is in Details (⌥⌘I), under Context at start."
    }

    static func singleRequestTitle(_ agent: AgentKind) -> String { agent == .codex ? "One turn" : "One request" }

    static func requests(_ timeline: SessionTimeline) -> String {
        Format.count(timeline.points.count, timeline.agent == .codex ? "turn" : "request")
    }

    /// "29K → 512K of 1.00M": where the session started, where it peaked, and the window it ran in.
    static func range(_ timeline: SessionTimeline) -> String {
        guard let first = timeline.points.first else { return "" }
        let peak = timeline.points.map(\.context).max() ?? first.context
        let window = timeline.contextWindow.map { " of \(Format.tokens($0))" } ?? ""
        return "\(Format.tokens(first.context)) → \(Format.tokens(peak))\(window)"
    }

    /// How near the split came to the vendor's own counter, over the session.
    ///
    /// Nil where there is nothing to compare: a Codex thread has a counter and no split, and a session whose
    /// pairs are all breaks has no measured growth. Inside ±10 % the badge states the distance without a
    /// direction, because that is the target band for the split. Outside it the direction is named, since an
    /// overshoot and a shortfall have different causes. The current corpus result lives in Q36, not in UI copy.
    static func agreement(_ timeline: SessionTimeline) -> String? {
        guard let ratio = timeline.agreement, ratio.isFinite else { return nil }
        let off = (abs(ratio - 1) * 100).rounded()
        let scope = timeline.isComplete ? "the counter" : "the counter in the read portion"
        if SessionTimeline.agreementBand.contains(ratio) { return "parts within \(off.clampedInt)% of \(scope)" }
        return "parts run \(off.clampedInt)% \(ratio > 1 ? "above" : "below") \(scope)"
    }

    static func attributionSummary(_ timeline: SessionTimeline) -> String? {
        guard timeline.hasParts, timeline.points.contains(where: { !$0.isBaseline }) else { return nil }
        let scope = timeline.isComplete ? "Growth between requests" : "Growth between requests in the read portion"
        let residual = TimelineReadout.residuals(in: timeline.points)
        var parts = ["\(scope) (tokens)", "\(timeline.measuredGrowth.formatted()) recorded",
                     "\(timeline.attributedGrowth.formatted()) in named estimates"]
        if residual.unattributed > 0 { parts.append("\(residual.unattributed.formatted()) unattributed") }
        if residual.excess > 0 { parts.append("\(residual.excess.formatted()) in overestimates") }
        return parts.joined(separator: " · ")
    }

    static func uncertainSplitNote(_ timeline: SessionTimeline) -> String? {
        guard timeline.hasParts, let ratio = timeline.agreement, ratio.isFinite,
              !SessionTimeline.agreementBand.contains(ratio) else { return nil }
        return "The named bands do not explain the recorded context growth closely enough to support a change based on their sizes. Use the counter for scale and inspect the underlying records before removing an input."
    }

    /// "1 compaction · 2 context resets". Named, and only "compaction" where the boundary record says so.
    static func gaps(_ timeline: SessionTimeline) -> String? {
        guard !timeline.gaps.isEmpty else { return nil }
        var compactions = 0, resets = 0
        for gap in timeline.gaps {
            if case .compaction = gap.cause { compactions += 1 } else { resets += 1 }
        }
        var parts: [String] = []
        if compactions > 0 { parts.append(Format.count(compactions, "compaction")) }
        if resets > 0 { parts.append(Format.count(resets, "context reset")) }
        return parts.joined(separator: " · ") + ", drawn as breaks"
    }

    /// Said only where a bar stands for more than one request — a turn, on a Codex thread, the unit the header
    /// counts in — so the axis is not read as a request number it is not. The longest session here is 793
    /// requests and draws 3 to a bar.
    ///
    /// The bucket is the widest column, not the first: a reset closes the bucket it falls in early, and one inside
    /// the first left a chart whose bars stood for 1, 2 and 1 requests with no note at all. `agent` defaults to
    /// Claude Code, as `singleRequestDetail` does.
    static func perBar(_ columns: [TimelineColumn], agent: AgentKind = .claude) -> String? {
        guard let span = columns.map(\.span).max(), span > 1 else { return nil }
        return Format.count(span, agent == .codex ? "turn" : "request") + " per bar"
    }

    /// Why a Codex thread's bars have a height and no split.
    static func splitNote(_ timeline: SessionTimeline) -> String? {
        guard !timeline.hasParts else { return nil }
        if timeline.agent == .antigravity { return "Each bar shows the prompt tokens Antigravity recorded for one model request, including cached tokens." }
        return "\(timeline.agent.displayName) writes one cumulative counter per turn and nothing that says what moved it, so these bars have a height and no split."
    }

    static func deferredToolNote(_ timeline: SessionTimeline) -> String? {
        guard timeline.deferredToolNameMentions > 0 else { return nil }
        return "\(Format.count(timeline.deferredToolNameMentions, "deferred tool name mention")) recorded near unexplained growth. These records do not show whether the definitions entered context, so Herdway leaves that growth unattributed."
    }
}

/// One session's shape, under the table that lists them.
///
/// The inspector answers what a session *is*; this answers what shape it *had*, which its two context
/// numbers — at the start, at the end — could only bracket. The split is built on the first selection and
/// kept by `model.timelines`: in memory for the eight most recent, which used to live in this view's own state
/// and went with it whenever Sessions closed, and on disk keyed by the transcript's size and time, the build
/// and the parser (`TimelineCache`). The fixed-size Release measurements are in TIMELINE_PERF_RECEIPT.md.
struct SessionTimelinePane: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var onClose: (() -> Void)? = nil

    /// Changes when `model.timelines` has gained this pane's timeline. The store publishes nothing, so reading
    /// this is what redraws the one view that asked.
    @State private var stored = 0
    @State private var scope: InputScope = .thisSession
    @State private var windowInputs = WindowInputs()
    @State private var loadedWindowKey: String?
    @State private var selectedInput: LargestInputRow.ID?

    enum InputScope: String, CaseIterable, Identifiable {
        case thisSession, allSessions
        var id: String { rawValue }
        var title: String { HerdwayL10n.string(self == .thisSession ? "This session" : "All sessions") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            content
        }
        .pageGutter().padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: timelineKey) { await load() }
        .task(id: windowKey) { await loadWindow() }
        // The largest-inputs row picked in one session is not a row of the next: ids like `Bash|` recur in most.
        .onChange(of: session.id) { selectedInput = nil }
    }

    // MARK: Building

    /// The store does the work off the main actor: a `View`'s `task` runs on the main actor, and parsing a large
    /// transcript there would hold the window on every click.
    ///
    /// `RequestTimeline.build` is one synchronous walk, so moving the selection does not stop a walk already
    /// running. The store keeps what it finishes — the session it belongs to reopens at once — and this pane,
    /// showing another session by then, draws by its own key and is not disturbed.
    private func load() async {
        let key = timelineKey
        let started = Date()
        guard let resolution = try? await model.timelines.load(session, key: key, calibration: model.sessions.toolCalibration),
              !Task.isCancelled, key == timelineKey else { return }
        // What the selection actually cost, stamped by the code that pays for it. T3's acceptance is a number
        // about the shipped app and the test bundle cannot answer it: `@testable import` needs
        // `-enable-testing`, which the Release configuration does not set. This stamp measures the build — or the
        // read of a kept timeline — through completion, before the SwiftUI chart has drawn; it writes nothing
        // without `-herdway.readyFile`. The delivery receipt calls it a build stamp, not visible-render latency.
        // `tools/timeline_probe.sh` reads the number after `timeline`; the source comes last.
        let timeline = resolution.timeline
        Snapshotter.note(String(format: "timeline %.3f  %d requests  %d parts  %@  %@",
                                Date().timeIntervalSince(started), timeline.points.count,
                                timeline.points.reduce(0) { $0 + $1.parts.count },
                                URL(fileURLWithPath: session.transcriptPath).lastPathComponent as NSString,
                                TimelinePaneCopy.stampSource(resolution) as NSString))
        stored &+= 1
    }

    /// The pane's key for the store. The index's stamp is part of it because a running session's transcript
    /// grows: after a rescan re-indexed it, a timeline built from the shorter file is the wrong shape, and the
    /// record id alone would keep showing it. The store checks the file itself before it reuses anything.
    private var timelineKey: String {
        "\(session.id)|\(model.sessions.indexedAt?.timeIntervalSince1970 ?? 0)|\(model.sessionIndexRevision)"
    }

    /// Rebuilt when the scope changes and when the index does, so the window figures cannot outlive the scan
    /// that produced them.
    private var windowKey: String {
        "\(scope.rawValue)|\(model.sessions.indexedAt?.timeIntervalSince1970 ?? 0)|\(model.sessionIndexRevision)"
    }

    private func loadWindow() async {
        guard scope == .allSessions else { return }
        let key = windowKey
        let records = model.sessions.sessions
        let calibration = model.sessions.toolCalibration
        let work = Task.detached(priority: .userInitiated) {
            LargestInputs.window(records, calibration: calibration)
        }
        let computed = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, key == windowKey else { return }
        windowInputs = computed
        loadedWindowKey = key
    }

    // MARK: The pane

    /// The one built for this key or, while that one is being read, the newest one for the same session
    /// (`TimelineStore.drawn`). A session opened before is drawn by the first frame after coming back.
    private var timeline: SessionTimeline? {
        _ = stored
        return model.timelines.drawn(key: timelineKey, recordID: session.id)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                AgentBadge(agent: session.agent)
                Text(RecentSessions.title(session))
                    .font(.herdwaySectionTitle).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .help(RecentSessions.title(session))
                Spacer(minLength: 4)
                if let file = DiskLocation.transcript(of: session) {
                    RevealInFinderButton(location: file, compact: true) { SessionFinderMenu(session: session) }
                }
                if let onClose { SessionDetailCloseButton(close: onClose) }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    timelineMetadata
                    Spacer(minLength: 6)
                    resumeActions
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { timelineMetadata }
                    FlowRow(spacing: 8, rowSpacing: 5) { resumeActions }
                }
            }
        }
    }

    @ViewBuilder private var resumeActions: some View {
        SessionResumeButton(session: session)
        SessionContinueButton(session: session, prominent: true)
    }

    @ViewBuilder private var timelineMetadata: some View {
        if let path = session.associatedProjectPath.map(ProjectAssembler.normalize),
           model.inventory.projects.contains(where: { $0.path == path }) {
            Button {
                model.projectRequest = path
                model.navigate(to: .projects)
            } label: {
                Label(session.projectLabel, systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.inlineLink)
            .font(.callout.weight(.medium))
            .accessibilityLabel("Open project \(session.projectLabel)")
            .help(FS.abbreviate(path))
            .frame(maxWidth: 160, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
        }
        if let timeline, !timeline.points.isEmpty {
            Text(TimelinePaneCopy.requests(timeline)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            Text(TimelinePaneCopy.range(timeline)).font(.caption.monospacedDigit()).lineLimit(1)
        }
        if let dominant = session.dominantEffort {
            Text("Effort \(session.effortIsMixed ? "mixed" : dominant)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .help(SessionsView.effortHelp(session, dominant: dominant))
        }
        if let timeline, let badge = TimelinePaneCopy.agreement(timeline) {
            Text(badge).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .noteHelp(ScreenNote.timelineAttribution)
        }
    }

    @ViewBuilder private var content: some View {
        if let timeline {
            switch TimelinePaneCopy.state(timeline, agent: session.agent) {
            case .chart:
                GeometryReader { geometry in
                    if geometry.size.width >= 720 {
                        HSplitView {
                            ScrollView { chartSide(timeline).frame(maxWidth: .infinity, alignment: .leading) }
                                .takingOfferedSpace()
                                .frame(minWidth: 420, maxWidth: .infinity)
                            inputsSide(timeline)
                                .takingOfferedSpace()
                                .frame(minWidth: 280, idealWidth: 340, maxWidth: 420)
                        }
                        .takingOfferedSpace()
                    } else {
                        // Opening Details can leave less than the two native columns' combined minimum.
                        // Stack and scroll them so neither pushes the table out of place or hides controls.
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                chartSide(timeline)
                                Divider()
                                inputsSide(timeline).frame(height: 320)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            case .singleRequest:
                EmptyHint(title: TimelinePaneCopy.singleRequestTitle(session.agent), detail: TimelinePaneCopy.singleRequestDetail(session.agent), symbol: "chart.bar")
            case .nothingRead(let reason):
                EmptyHint(title: "Nothing to draw", detail: reason, symbol: "chart.bar")
            }
        } else {
            // The split is being built: a first open, or a transcript that changed since it was kept. Large
            // transcripts are still read in full and can exceed the measured fast-path size, so keep a visible
            // progress state while the detached walk runs.
            VStack(spacing: 8) {
                ProgressView("Building timeline…")
                if let detail = TimelinePaneCopy.loadingDetail(transcriptBytes: session.transcriptBytes,
                                                               agent: session.agent) {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(maxHeight: .infinity)
        }
    }

    private func chartSide(_ timeline: SessionTimeline) -> some View {
        let columns = TimelineColumns.build(timeline)
        return VStack(alignment: .leading, spacing: 6) {
            if let summary = TimelinePaneCopy.attributionSummary(timeline) {
                Text(summary).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            RequestTimelineChart(timeline: timeline, onSelectPath: { path in
                scope = .thisSession
                selectedInput = LargestInputs.session(timeline).first { $0.path == path }?.id
            })
            // One chart per session. A timeline already in the store is drawn at once, so the chart never left the
            // hierarchy between two sessions, and the bar pinned in one opened pinned — at the same index, or at
            // the last bar — in the next, which nobody had clicked.
            .id(timeline.recordID)
            HStack(spacing: 10) {
                if let gaps = TimelinePaneCopy.gaps(timeline) {
                    Label(gaps, systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.caption).foregroundStyle(.secondary)
                        .noteHelp(ScreenNote.timelineGap)
                }
                if let note = TimelinePaneCopy.splitNote(timeline) {
                    Label(note, systemImage: "chart.bar").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if !timeline.isComplete, let reason = timeline.truncationReason {
                    Label(reason, systemImage: "scissors").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let perBar = TimelinePaneCopy.perBar(columns, agent: timeline.agent) {
                    Label(perBar, systemImage: "rectangle.compress.vertical").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
            if let note = TimelinePaneCopy.deferredToolNote(timeline) {
                Label(note, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = TimelinePaneCopy.uncertainSplitNote(timeline) {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func inputsSide(_ timeline: SessionTimeline) -> some View {
        let loadingWindow = scope == .allSessions && loadedWindowKey != windowKey
        let rows = scope == .thisSession ? LargestInputs.session(timeline) : (loadingWindow ? [] : windowInputs.rows)
        return VStack(alignment: .leading, spacing: 8) {
            handoffInsetCard
            Picker("Scope", selection: $scope) {
                ForEach(InputScope.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 180)
            if loadingWindow {
                ProgressView("Reading files across sessions…")
                    .frame(maxWidth: .infinity)
                    .frame(height: 120)
            } else {
                switch model.state(.sessions, hasValue: !rows.isEmpty) {
                case .scanning:
                    Color.clear.frame(height: 120).frame(maxWidth: .infinity)
                case .empty:
                    EmptyHint(title: scope == .thisSession ? "No tool results" : "No files read",
                              detail: scope == .thisSession
                                      ? "No tool results were recorded for this session. Herdway cannot attribute growth beyond the parts present in its records."
                                      : "No session in the window read a file with a tool whose result is the file's own content.",
                              symbol: "doc.text.magnifyingglass")
                case .value:
                    inputsTable(rows)
                }
                NoteText(note: coverageNote(rows))
            }
            Spacer(minLength: 0)
        }
    }

    /// Recessed MemoPier handoff summary card inside the lower Sessions detail pane.
    @ViewBuilder
    private var handoffInsetCard: some View {
        let promptText = session.firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let changedCount = session.filesChangedInTree ?? session.filesChanged ?? 0
        let canHandoff = HandoffNote.available(session) == nil
        if canHandoff || !promptText.isEmpty || changedCount > 0 {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    SuiteBadge(project: .memoPier, suffix: "Handoff note")
                    Spacer(minLength: 4)
                    if canHandoff {
                        HandoffNoteButton(session: session, compact: true,
                                          labelOverride: "Copy note",
                                          accessibilityLabelOverride: "Copy handoff summary")
                    }
                }
                if !promptText.isEmpty {
                    Text(promptText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if changedCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.doc").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                        Text(Format.count(changedCount, "file") + " changed"
                             + (model.editFacts.uncommitted.contains(session.id) ? " · uncommitted edits" : ""))
                            .font(.herdwayMono)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.bottom, 6)
            Divider()
        }
    }

    private func inputsTable(_ rows: [LargestInputRow]) -> some View {
        Table(rows, selection: $selectedInput) {
            TableColumn("Input") { (r: LargestInputRow) in
                Text(r.label).font(.caption).lineLimit(1).truncationMode(.middle).help(r.path ?? r.label)
            }.width(min: 140, ideal: 220)
            TableColumn("Tokens") { (r: LargestInputRow) in
                Text(Format.tokens(r.tokens)).font(.caption.monospacedDigit())
            }.width(80).alignment(.numeric)
            TableColumn("Reads") { (r: LargestInputRow) in
                Text("\(r.reads)").font(.caption.monospacedDigit())
            }.width(55).alignment(.numeric)
            TableColumn("Sessions") { (r: LargestInputRow) in
                Text("\(r.sessions)").font(.caption.monospacedDigit())
            }.width(70).alignment(.numeric)
            TableColumn("Open") { (r: LargestInputRow) in
                // `PathLink`'s two buttons without its path label, which would not fit a 60 pt column and is
                // already the Input column beside it.
                if let path = r.path {
                    HStack(spacing: 4) {
                        Button { model.reveal(path) } label: { Image(systemName: "magnifyingglass.circle") }
                            .buttonStyle(.plain).help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
                        Button { model.openInEditor(path) } label: { Image(systemName: "square.and.pencil") }
                            .buttonStyle(.plain).help("Open in editor").accessibilityLabel("Open in editor")
                    }
                } else {
                    Text("—").font(.caption).foregroundStyle(.secondary)
                }
            }.width(60)
        }
        .tableFitsContent(rows: rows.count)
    }

    /// The one sentence under the table, from the catalogue: what the rows cover, which is not obvious and
    /// differs by scope.
    private func coverageNote(_ rows: [LargestInputRow]) -> ScreenNote {
        scope == .thisSession
            ? ScreenNote.largestInputsInThisSession(fileShare: LargestInputs.fileShare(rows))
            : ScreenNote.largestInputsAcrossTheWindow(files: windowInputs.files,
                                                      sessions: windowInputs.sessions, shown: rows.count)
    }
}

/// Prepares resume and continuation availability for a visible session row without forcing uncached
/// continuation lookups on every mount or scroll; `force: true` only runs when `memoryRevision` advances.
struct SessionRowPreparation: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    @State private var lastMemoryRevision: Int?

    private struct Key: Equatable {
        let session: SessionRecord
        let memoryRevision: Int
    }

    func body(content: Content) -> some View {
        content.task(id: Key(session: session, memoryRevision: model.memoryRevision)) {
            let revision = model.memoryRevision
            let memoryChanged = lastMemoryRevision != nil && lastMemoryRevision != revision
            if lastMemoryRevision == nil { lastMemoryRevision = revision }
            await model.resumeLocations.check(session)
            await model.prepareContinuation(session, force: memoryChanged)
            if !Task.isCancelled { lastMemoryRevision = revision }
        }
    }
}
