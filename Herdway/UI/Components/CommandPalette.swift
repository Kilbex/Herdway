import SwiftUI

// MARK: - What the palette can reach
//
// ⌘K knew fourteen places: the seven sections, the six inventory tabs and Switches. Everything a person usually
// wants from it is one level further in — a project by name, the session from this morning, one skill, one MCP
// server — and reaching any of them meant picking the section, then scrolling or typing into that section's own
// search field. The palette now finds the things themselves, and the handful of actions that have a menu item
// but no button on the screen you are looking at. The fourteen destinations are unchanged and still come first,
// through `NavDestination.matching`, so every search that worked before returns what it returned before.

/// An action the palette can run rather than a place it can open.
enum PaletteCommand: String, CaseIterable, Sendable {
    case refresh, usage, quotas, benchServers, settings, backups, revealBackups

    var title: String {
        switch self {
        case .refresh: HerdwayL10n.string("Refresh everything")
        case .usage: HerdwayL10n.string("Usage by agent")
        case .quotas: HerdwayL10n.string("Quota windows")
        case .benchServers: HerdwayL10n.string("Bench MCP servers")
        case .settings: HerdwayL10n.string("Open Settings")
        case .backups: HerdwayL10n.string("Backups & undo")
        case .revealBackups: HerdwayL10n.string("Reveal backups in Finder")
        }
    }

    var subtitle: String {
        switch self {
        case .refresh: HerdwayL10n.string("Rescan agent folders, sessions and running processes")
        case .usage: HerdwayL10n.string("Compare activity, tokens and estimated costs")
        case .quotas: HerdwayL10n.string("View remaining capacity and reset times")
        case .benchServers: HerdwayL10n.string("Time personal servers and trusted local project servers")
        case .settings: HerdwayL10n.string("History window, costs, menu bar, editor")
        case .backups: HerdwayL10n.string("Every change Herdway made, with Restore")
        case .revealBackups: HerdwayL10n.string("The folder Herdway writes a backup to before every change")
        }
    }

    var symbol: String {
        switch self {
        case .refresh: "arrow.clockwise"
        case .usage: "chart.bar.xaxis"
        case .quotas: "gauge.with.dots.needle.67percent"
        case .benchServers: "stopwatch"
        case .settings: "gearshape"
        case .backups: "arrow.uturn.backward"
        case .revealBackups: "folder"
        }
    }

    var shortcut: String? {
        switch self {
        case .refresh: "⌘R"
        case .settings: "⌘,"
        default: nil
        }
    }

    /// Words a person might type for it that are not in its title.
    var keywords: String {
        switch self {
        case .refresh: "rescan reload scan update"
        case .usage: "tokens costs activity chart history"
        case .quotas: "quotas limits reset remaining capacity quotapier"
        case .benchServers: "benchmark measure startup cold start mcp"
        case .settings: "preferences options configure"
        case .backups: "restore revert history undo"
        case .revealBackups: "finder files backup"
        }
    }
}

/// One row of the palette.
struct PaletteItem: Identifiable, Hashable, Sendable {
    /// The groups, in the order they are drawn.
    enum Kind: Int, CaseIterable, Sendable {
        case destination, command, project, session, skill, server, agent

        var heading: String {
            switch self {
            case .destination: HerdwayL10n.string("Go to")
            case .command: HerdwayL10n.string("Actions")
            case .project: HerdwayL10n.string("Projects")
            case .session: HerdwayL10n.string("Sessions")
            case .skill: HerdwayL10n.string("Skills")
            case .server: HerdwayL10n.string("MCP servers")
            case .agent: HerdwayL10n.string("Agents")
            }
        }

        /// The most rows a group shows for one query. The header says how many more there were, so a cap is a
        /// reason to keep typing rather than a silent cut.
        var limit: Int {
            switch self {
            case .destination: 14
            case .command: 5
            case .session: 6
            case .project, .skill, .server: 5
            case .agent: 6
            }
        }
    }

    enum Target: Hashable, Sendable {
        case destination(NavDestination)
        case project(path: String)
        case session(id: String)
        case skill(id: String)
        case server(id: String)
        case agent(AgentKind)
        case command(PaletteCommand)

        /// ⌘↵ shows it in Finder instead of opening it here, as it does in Spotlight: a project's folder, a
        /// session's own file.
        var revealsInFinder: Bool {
            switch self {
            case .project, .session: true
            default: false
            }
        }
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let symbol: String
    var agent: AgentKind? = nil
    var shortcut: String? = nil
    let target: Target
    /// The newer of two equally good matches comes first.
    var recency: Date? = nil
    /// Ranked below an equally good match: a project whose folder is gone is rarely the one being looked for.
    var demoted = false
    /// The associated project or the capability's source. Both distinguish identically named records.
    var sourcePath: String?
    /// Lower-cased once, when the catalogue is built, rather than on every keystroke for every row.
    let titleKey: String
    let searchKey: String

    /// `searchesSubtitle` is off for the actions, which carry keywords of their own: their descriptions name
    /// Herdway, and "herdway" put "Backups & undo" above a project named herdway.
    init(id: String, kind: Kind, title: String, subtitle: String, symbol: String, agent: AgentKind? = nil,
         shortcut: String? = nil, target: Target, recency: Date? = nil, demoted: Bool = false,
         keywords: String = "", searchesSubtitle: Bool = true, sourcePath: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.agent = agent
        self.shortcut = shortcut
        self.target = target
        self.recency = recency
        self.demoted = demoted
        self.sourcePath = sourcePath
        self.titleKey = PaletteCatalog.fold(title)
        self.searchKey = PaletteCatalog.fold((searchesSubtitle ? subtitle + " " : "") + keywords)
    }
}

/// A group of rows under one heading, and how many rows matched before the cap.
struct PaletteSection: Identifiable, Hashable, Sendable {
    var id: PaletteItem.Kind { kind }
    let kind: PaletteItem.Kind
    let items: [PaletteItem]
    let matched: Int
    var heading: String? = nil
}

/// Everything the palette can offer, built once when it opens.
struct PaletteCatalog: Sendable {
    /// Copies share an identity; replacing a catalogue invalidates a view's one-query result cache.
    private(set) var revision = UUID()
    var items: [PaletteItem] = [] {
        didSet { revision = UUID() }
    }

    static var destinations: [PaletteItem] {
        NavDestination.all.map { d in
            PaletteItem(id: "go/" + d.id, kind: .destination, title: d.title, subtitle: d.subtitle, symbol: d.symbol,
                        shortcut: d.shortcutLabel, target: .destination(d), keywords: d.aliases)
        }
    }

    static var commands: [PaletteItem] {
        PaletteCommand.allCases.map { c in
            PaletteItem(id: "do/" + c.rawValue, kind: .command, title: c.title, subtitle: c.subtitle, symbol: c.symbol,
                        shortcut: c.shortcut, target: .command(c), keywords: c.keywords, searchesSubtitle: false)
        }
    }

    /// The things the model holds, as rows. Sessions are the ones a person started — not the runs they spawned,
    /// and not the runs an agent opened and never used — because those are the ones anyone searches for by name.
    @MainActor static func build(from model: AppModel) -> PaletteCatalog {
        build(inventory: model.inventory, sessions: model.sessions.sessions)
    }

    static func build(inventory: Inventory, sessions: [SessionRecord]) -> PaletteCatalog {
        var items = destinations + commands
        // This builder runs off-main. Keep its formatter private to the task instead of sharing the UI's
        // non-Sendable RelativeDateTimeFormatter, and use one clock for all rows in this snapshot.
        let relative = RelativeDateTimeFormatter()
        relative.locale = HerdwayLocalization.activeLocale
        relative.unitsStyle = .abbreviated
        let now = Date()
        for p in inventory.projects {
            items.append(PaletteItem(id: "project/" + p.path, kind: .project, title: p.name,
                                     subtitle: p.displayPath + (p.exists ? "" : " · " + HerdwayL10n.string("folder missing")),
                                     symbol: p.exists ? "folder" : "folder.badge.questionmark",
                                     target: .project(path: p.path), recency: p.lastUsed, demoted: !p.exists))
        }
        for s in sessions where !s.isChild && !s.isEmptyRun {
            if Task.isCancelled { return PaletteCatalog(items: destinations + commands) }
            let project = s.effectiveProjectAssociation
            let recent = RecentSessions.activityDate(s)
            let when = recent.map { abs($0.timeIntervalSince(now)) < 1 ? HerdwayL10n.string("just now") : relative.localizedString(for: $0, relativeTo: now) } ?? HerdwayL10n.string("no date")
            items.append(PaletteItem(id: "session/" + s.id, kind: .session,
                                     title: RecentSessions.title(s),
                                     subtitle: "\(project.label) · \(s.agent.shortName) · \(when)",
                                     symbol: "text.bubble", agent: s.agent, target: .session(id: s.id),
                                     recency: recent, keywords: String(s.firstPrompt.prefix(160)), sourcePath: project.path))
        }
        for g in SkillGrouping.group(inventory.skills) {
            let s = g.primary
            items.append(PaletteItem(id: "skill/" + g.id, kind: .skill, title: s.name,
                                     subtitle: s.description.isEmpty ? s.scope.displayName : String(s.description.prefix(120)),
                                     symbol: "sparkles", agent: s.agent, target: .skill(id: g.id),
                                     recency: g.lastUsed, keywords: s.description, sourcePath: s.path))
        }
        for m in inventory.mcpServers {
            items.append(PaletteItem(id: "server/" + m.id, kind: .server, title: m.name,
                                     subtitle: "\(m.agent.shortName) · \(m.transport.label) · \(HerdwayL10n.string(m.enabled ? "enabled" : "disabled"))",
                                     symbol: "server.rack", agent: m.agent, target: .server(id: m.id),
                                     recency: m.lastUsed, keywords: m.displayCommand, sourcePath: m.sourceFile))
        }
        let installedLabel = HerdwayL10n.string("installed")
        for a in inventory.agents where a.isInstalled {
            items.append(PaletteItem(id: "agent/" + a.kind.rawValue, kind: .agent, title: a.kind.displayName,
                                     subtitle: a.version.map { "v\($0) · \(installedLabel)" } ?? installedLabel,
                                     symbol: a.kind.symbol, agent: a.kind, target: .agent(a.kind),
                                     recency: a.lastActivity, keywords: a.kind.cliName, sourcePath: a.homeExists ? a.homePath : a.cliPath))
        }
        return PaletteCatalog(items: items)
    }

    /// A string as the palette compares it: lower-cased and without accents, on both sides of every comparison. Every
    /// other search in the app is insensitive to both (`localizedStandardContains`, and this palette's own highlight),
    /// but a title was only lower-cased, so "cafe" found nothing in a session called "Café planning" and "resume" nothing
    /// in a project called Résumé.
    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// How well `item` matches every word of the query, or nil when one of them does not match at all.
    ///
    /// Title before everything else, and the start of the title or of a word in it before the middle of one:
    /// "atl" should put atlas-web above a session that mentions Atlas somewhere in its prompt. A word that
    /// matches only as letters in order ("aweb") still counts, last, so a half-remembered name finds something.
    static func score(_ item: PaletteItem, words: [String]) -> Int? {
        var total = 0
        for word in words {
            let title = item.titleKey
            if title == word { total += 100 }
            else if title.hasPrefix(word) { total += 70 }
            else if startsAWord(word, in: title) { total += 50 }
            else if title.contains(word) { total += 30 }
            else if item.searchKey.contains(word) { total += 10 }
            else if word.count >= 3, isSubsequence(word, of: title) { total += 4 }
            else { return nil }
        }
        return total
    }

    private static func startsAWord(_ word: String, in text: String) -> Bool {
        for separator in [" ", "-", "_", "/", ".", "·"] where text.contains(separator + word) { return true }
        return false
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var it = haystack.makeIterator()
        outer: for c in needle {
            while let h = it.next() { if h == c { continue outer } }
            return false
        }
        return true
    }

    /// What a row is ranked by: its match, less a fixed step when it is demoted. A step rather than a factor, so
    /// a demoted exact name (100 → 60) still ranks above a live row that only matched mid-word (30).
    static func rank(_ item: PaletteItem, score: Int) -> Int { score - (item.demoted ? 40 : 0) }

    private struct Ranked {
        var item: PaletteItem
        var score: Int

        func precedes(_ other: Ranked) -> Bool {
            if score != other.score { return score > other.score }
            let date = item.recency ?? .distantPast, otherDate = other.item.recency ?? .distantPast
            if date != otherDate { return date > otherDate }
            return item.title.localizedStandardCompare(other.item.title) == .orderedAscending
        }
    }

    /// The rows for `query`, grouped and capped. With nothing typed, three recent conversations lead.
    ///
    /// Groups are ordered by their best row, so the row highlighted when the palette opens — the first — is the
    /// best match on the page and Return opens it. A named Overview page wins over an incidental
    /// match in the parent section's keywords or in another section's subtitle.
    func search(_ query: String, scope: PaletteScope = .all) -> [PaletteSection] {
        let words = Self.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        if words.isEmpty && scope == .all {
            var recent: [PaletteItem] = []
            for item in items where item.kind == .session && item.recency != nil {
                let position = recent.firstIndex {
                    if item.recency != $0.recency { return (item.recency ?? .distantPast) > ($0.recency ?? .distantPast) }
                    return item.id < $0.id
                } ?? recent.endIndex
                guard position < 3 else { continue }
                recent.insert(item, at: position)
                if recent.count > 3 { recent.removeLast() }
            }
            let lead = recent.isEmpty ? [] : [PaletteSection(kind: .session, items: Array(recent.prefix(3)),
                                                            matched: min(3, recent.count), heading: HerdwayL10n.string("Pick up where you left off"))]
            return lead + [PaletteSection(kind: .destination, items: Self.destinations, matched: Self.destinations.count),
                    PaletteSection(kind: .command, items: Self.commands, matched: Self.commands.count)]
        }
        var sections: [PaletteSection] = []
        // The fourteen destinations keep the rule they have always been searched by, so no query that found a
        // section before finds a different one now.
        let places = Set(NavDestination.matching(query).map { "go/" + $0.id })
        let destinationRows = Self.destinations.filter { places.contains($0.id) }
        if scope.includes(.destination) && !destinationRows.isEmpty {
            sections.append(PaletteSection(kind: .destination, items: destinationRows, matched: destinationRows.count))
        }
        // Retain only the rows that can be drawn. Broad queries used to allocate and sort every matching
        // session, even though this group displays six. Equal ranks keep source order, like stable sorted().
        var scored: [PaletteItem.Kind: [Ranked]] = [:]
        var matched: [PaletteItem.Kind: Int] = [:]
        for item in items where item.kind != .destination && scope.includes(item.kind) {
            guard let s = Self.score(item, words: words) else { continue }
            matched[item.kind, default: 0] += 1
            let row = Ranked(item: item, score: Self.rank(item, score: s))
            let position = scored[item.kind, default: []].firstIndex { row.precedes($0) }
                ?? scored[item.kind, default: []].endIndex
            guard position < item.kind.limit else { continue }
            scored[item.kind, default: []].insert(row, at: position)
            if scored[item.kind, default: []].count > item.kind.limit { scored[item.kind]?.removeLast() }
        }
        var groups: [(section: PaletteSection, best: Int)] = []
        for kind in PaletteItem.Kind.allCases where kind != .destination {
            guard let rows = scored[kind], !rows.isEmpty else { continue }
            groups.append((PaletteSection(kind: kind, items: rows.map(\.item), matched: matched[kind, default: 0]),
                           rows[0].score))
        }
        // Stable on ties, so two groups that match equally well keep the order the kinds are declared in.
        let ordered = groups.enumerated().sorted { a, b in
            a.element.best != b.element.best ? a.element.best > b.element.best : a.offset < b.offset
        }
        var results = ordered.map(\.element.section)
        if ["usage", "usage by agent", "quota", "quotas", "quota windows"].contains(words.joined(separator: " ")),
           let page = results.firstIndex(where: { $0.kind == .command }) {
            sections.insert(results.remove(at: page), at: 0)
        }
        return sections + results
    }
}

/// Exactly one result, owned by the open palette. Selection, focus and unrelated model updates reuse it;
/// changed text or a replaced catalogue computes a new result. No session payloads survive a closed palette.
@MainActor
final class PaletteSearchMemo {
    private var revision: UUID?
    private var query: String?
    private var scope: PaletteScope?
    private var sections: [PaletteSection] = []
    private(set) var computations = 0

    func search(_ query: String, in catalog: PaletteCatalog, scope: PaletteScope = .all) -> [PaletteSection] {
        if revision != catalog.revision || self.query != query || self.scope != scope {
            sections = catalog.search(query, scope: scope)
            revision = catalog.revision
            self.query = query
            self.scope = scope
            computations += 1
        }
        return sections
    }
}

// MARK: - The palette

/// ⌘K: go anywhere, find anything, run an action — without leaving the keyboard.
struct QuickNavigationView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var focusRequest = 0
    @State private var query = ""
    @State private var scope: PaletteScope = .all
    private enum Selection: Equatable {
        case keyboard(String), preview(String)

        var id: String {
            switch self {
            case .keyboard(let id), .preview(let id): id
            }
        }
    }
    @State private var selection: Selection?
    @State private var searchMemo = PaletteSearchMemo()
    let catalog: PaletteCatalog
    let isLoading: Bool
    let navigate: (NavDestination) -> Void
    let perform: ((PaletteItem.Target) -> Void)?
    let sessionByID: (String) -> SessionRecord?
    let reveal: ((DiskLocation) -> Void)?
    let close: () -> Void

    init(catalog: PaletteCatalog = PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands),
         isLoading: Bool = false,
         initialQuery: String = "",
         navigate: @escaping (NavDestination) -> Void,
         perform: ((PaletteItem.Target) -> Void)? = nil,
         sessionByID: @escaping (String) -> SessionRecord? = { _ in nil },
         reveal: ((DiskLocation) -> Void)? = nil,
         close: @escaping () -> Void = {}) {
        self.catalog = catalog
        self.isLoading = isLoading
        self.navigate = navigate
        self.perform = perform
        self.sessionByID = sessionByID
        self.reveal = reveal
        self.close = close
        _query = State(initialValue: initialQuery)
    }

    private var sections: [PaletteSection] { searchMemo.search(query, in: catalog, scope: scope) }
    var body: some View {
        let sections = self.sections
        let rows = sections.flatMap(\.items)
        let preview = selected(in: rows).map { PalettePreviewContent(item: $0, sessionByID: sessionByID) }
        let matched = sections.reduce(0) { $0 + $1.matched }
        GeometryReader { geometry in
            let wide = geometry.size.width >= 1_060
            let short = geometry.size.height < 410
            let listHeight = sections.reduce(0) { $0 + 30 + $1.items.count * 46 }
            let idealHeight = rows.isEmpty ? 380 : min(550, max(wide ? 400 : 340, (wide ? 150 : 284) + listHeight))
            let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
            VStack(spacing: 0) {
                searchField
                Picker("Search in", selection: $scope) {
                    ForEach(PaletteScope.allCases) { scope in Text(scope.title).tag(scope) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.bottom, 12)
                Divider()
                if let preview {
                    let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                    layout {
                        results(sections, selected: preview.item)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(HerdwayTheme.surface)
                        Divider()
                        PaletteResultPreview(content: preview, compact: !wide)
                            .frame(width: wide ? 306 : nil, height: wide ? nil : (short ? 88 : 126))
                    }
                } else if isLoading {
                    ProgressView("Loading workspace…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyResults
                }
                Divider()
                footer(shown: rows.count, matched: matched, preview: preview)
            }
            .frame(maxWidth: wide ? 850 : 640)
            .frame(height: min(CGFloat(idealHeight), geometry.size.height))
            .background(reduceTransparency ? AnyShapeStyle(HerdwayTheme.surface) : AnyShapeStyle(.regularMaterial))
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(HerdwayTheme.border, lineWidth: contrast == .increased ? 1.5 : 1).allowsHitTesting(false)
            }
            .overlay {
                if colorScheme == .dark && contrast != .increased {
                    shape.strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(0.08), location: 0), .init(color: .clear, location: 0.4)],
                                                      startPoint: .top, endPoint: .bottom), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: .black.opacity(contrast == .increased ? 0 : 0.24), radius: 22, y: 10)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: query) { selection = nil }
        .onChange(of: scope) { selection = nil; focusRequest += 1 }
        .onExitCommand(perform: close)
    }

    private var emptyResults: some View {
        let hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return EmptyHint(title: hasQuery
                             ? HerdwayL10n.format("Nothing matches “%@”", query)
                             : HerdwayL10n.format("No %@ here yet", scope.title.lowercased()),
                         detail: scope == .all ? "Try a project name, a conversation title or an action."
                            : "Search Everything to include the rest of your workspace.",
                         symbol: "magnifyingglass",
                         actionTitle: scope == .all ? "Clear search" : "Search Everything") {
            if scope == .all { query = "" } else { scope = .all }
            focusRequest += 1
        }
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "magnifyingglass", tint: HerdwayTheme.accentText, size: 32)
            PaletteSearchField(text: $query, prompt: scope.prompt, focusRequest: focusRequest, move: move,
                               open: { if let item = selected(in: sections.flatMap(\.items)) { run(item) } },
                               reveal: revealSelected, close: close)
                .frame(maxWidth: .infinity)
            if !query.isEmpty {
                Button { query = ""; focusRequest += 1 } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
            Button(action: close) { ShortcutKey(text: "esc") }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("Close")
        }
        .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 12)
    }

    private func results(_ sections: [PaletteSection], selected: PaletteItem) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.items) { item in
                                row(item, selected: item.id == selected.id).id(item.id)
                            }
                        } header: {
                            header(section)
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 10)
                .id(Self.listTopID)
            }
            .onChange(of: selection) { _, selection in
                guard case .keyboard(let id) = selection else { return }
                proxy.scrollTo(id, anchor: .center)
            }
            // A new query puts the highlight back on the first row, and the list has to follow it there. The scroll
            // view kept its offset across the change: after ↓ a few times, the next letter left the highlighted row —
            // the one Return opens — above the visible ones, and nothing on screen was highlighted at all.
            .onChange(of: query) { proxy.scrollTo(Self.listTopID, anchor: .top) }
            .onChange(of: scope) { proxy.scrollTo(Self.listTopID, anchor: .top) }
        }
    }

    private static let listTopID = "palette-list-top"

    private func header(_ section: PaletteSection) -> some View {
        HStack {
            Eyebrow(text: section.heading ?? section.kind.heading, tint: .secondary)
            Spacer()
            if section.matched > section.items.count {
                Text("\(section.items.count) of \(section.matched) · keep typing to narrow")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 5)
        .background(HerdwayTheme.surface)
        .accessibilityAddTraits(.isHeader)
    }

    private func row(_ item: PaletteItem, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        return HStack(spacing: 0) {
            Button { run(item) } label: {
                HStack(spacing: 10) {
                    icon(item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.highlighted(item.title, query: query)).font(.body).lineLimit(1)
                        Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let key = item.shortcut { ShortcutKey(text: key) }
                }
                .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(NavigationRowButtonStyle())
            .accessibilityLabel(item.title)
            .accessibilityValue(item.subtitle)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(item.kind == .command ? "Runs this action" : "Opens it")

            // A separate target lets a pointer or VoiceOver user inspect a row without opening it.
            // Passing over a different row on the way to Finder leaves the chosen preview in place.
            Button {
                selection = .preview(item.id)
                focusRequest += 1
            } label: {
                Image(systemName: selected ? "eye.fill" : "eye")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(selected ? HerdwayTheme.accentText : Color.secondary)
                    .frame(width: 30, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(NavigationRowButtonStyle())
            .accessibilityLabel("Preview \(item.title)")
            .accessibilityValue(item.subtitle)
            .help("Preview \(item.title)")
            .padding(.trailing, 4)
        }
        .background(selected ? HerdwayTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12) : .clear, in: shape)
        .overlay {
            if selected && contrast == .increased {
                shape.strokeBorder(HerdwayTheme.accent, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
    }

    private func icon(_ item: PaletteItem) -> some View {
        IconTile(symbol: item.symbol, tint: item.agent?.tileTint ?? HerdwayTheme.accentText, size: 28)
    }

    /// The keys under the list. The Finder chord is named only while the row it would act on is highlighted:
    /// a hint that is true of two kinds of row out of seven belongs to those two.
    nonisolated static func keyHints(revealable: Bool, runsAction: Bool = false) -> String {
        let action = runsAction ? "run" : "open"
        return revealable ? "↑ ↓ to choose   ↵ to \(action)   ⌘↵ to reveal in Finder   esc to close"
                          : "↑ ↓ to choose   ↵ to \(action)   esc to close"
    }

    private func footer(shown: Int, matched: Int, preview: PalettePreviewContent?) -> some View {
        HStack(spacing: 12) {
            if isLoading && preview != nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Loading workspace…").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if !isLoading {
                Text(shown < matched ? "\(shown) of \(Format.count(matched, "result"))" : Format.count(matched, "result"))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let preview {
                let revealable = preview.finderLocation != nil && reveal != nil
                let runsAction = preview.item.kind == .command
                keyHint("↑ ↓", title: "Choose")
                    .accessibilityLabel(Self.keyHints(revealable: revealable, runsAction: runsAction))
                if let location = preview.finderLocation, let reveal {
                    Button { reveal(location) } label: {
                        HStack(spacing: 6) {
                            Text("Reveal in Finder")
                            Text("⌘↵").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Reveal in Finder")
                    .accessibilityHint(location.menuSubtitle)
                    .help(location.menuSubtitle)
                }
                Button { run(preview.item) } label: {
                    HStack(spacing: 7) {
                        Text(runsAction ? "Run" : "Open")
                        Image(systemName: "return").font(.caption)
                    }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .accessibilityLabel("\(runsAction ? "Run" : "Open") \(preview.item.title)")
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 44)
        .background(HerdwayTheme.surface)
    }

    private func keyHint(_ key: String, title: String) -> some View {
        HStack(spacing: 5) {
            ShortcutKey(text: key)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The title with each typed word set in semibold where it occurs, so it is plain why a row matched.
    nonisolated static func highlighted(_ title: String, query: String) -> AttributedString {
        var out = AttributedString(title)
        for word in query.split(whereSeparator: \.isWhitespace) where !word.isEmpty {
            var searchStart = out.startIndex
            while searchStart < out.endIndex,
                  let range = out[searchStart...].range(of: String(word), options: [.caseInsensitive, .diacriticInsensitive]) {
                out[range].font = .body.weight(.semibold)
                searchStart = range.upperBound
            }
        }
        return out
    }

    private func move(_ delta: Int) {
        let rows = sections.flatMap(\.items)
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selection?.id } ?? 0
        let next = (current + delta + rows.count) % rows.count
        selection = .keyboard(rows[next].id)
    }

    private func selected(in rows: [PaletteItem]) -> PaletteItem? {
        rows.first { $0.id == selection?.id } ?? rows.first
    }

    /// ⌘↵: the highlighted project or session, in Finder. False when the row is anything else, so the key falls
    /// through to Return's own meaning rather than doing nothing.
    private func revealSelected() -> Bool {
        guard let reveal, let item = selected(in: sections.flatMap(\.items)), item.target.revealsInFinder,
              let location = PalettePreviewContent(item: item, sessionByID: sessionByID).finderLocation else { return false }
        reveal(location)
        return true
    }

    private func run(_ item: PaletteItem) {
        if case .destination(let d) = item.target {
            navigate(d)
        } else {
            perform?(item.target)
        }
    }
}
