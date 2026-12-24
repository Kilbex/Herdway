import SwiftUI
import Combine

/// Top-level sidebar sections. Order matters: it is the sidebar order.
///
/// Seven, from thirteen. Six of the old sections — Skills, Sub-Agents, MCP Servers, Rules & Commands, Hooks and
/// Plugins — are one Inventory section with a picker, and Switches is a tab of Agents. Nothing is removed from
/// the product: every table is the same table, every launch argument still resolves, and ⌘K still finds each of
/// them by its own name. What changed is how many places there are to look.
enum SidebarSection: String, CaseIterable, Identifiable, Hashable, Codable {
    case overview, doctor, projects, sessions, runtime, inventory, agents

    var id: String { rawValue }

    /// Visible context for unfamiliar section names; short enough for the narrowest sidebar.
    var navigationHint: String {
        switch self {
        case .overview: HerdwayL10n.string("At a glance")
        case .doctor: HerdwayL10n.string("Setup issues & fixes")
        case .projects: HerdwayL10n.string("By workspace")
        case .sessions: HerdwayL10n.string("Past conversations")
        case .runtime: HerdwayL10n.string("Running now")
        case .inventory: HerdwayL10n.string("Skills, servers, rules")
        case .agents: HerdwayL10n.string("Versions & settings")
        }
    }

    var subtitle: String {
        switch self {
        case .overview: HerdwayL10n.string("Your workspace at a glance")
        case .doctor: HerdwayL10n.string("A little care for a smoother workspace")
        case .projects: HerdwayL10n.string("Context, configuration, and activity by project")
        case .sessions: HerdwayL10n.string("Explore conversations, token usage, and cost")
        case .runtime: HerdwayL10n.string("See what’s running right now")
        case .inventory: HerdwayL10n.string("Skills, servers, rules and everything else installed")
        case .agents: HerdwayL10n.string("Installations, versions, and effective settings")
        }
    }

    var title: String {
        switch self {
        case .overview: HerdwayL10n.string("Overview")
        case .doctor: HerdwayL10n.string("Doctor")
        case .projects: HerdwayL10n.string("Projects")
        case .sessions: HerdwayL10n.string("Sessions")
        case .runtime: HerdwayL10n.string("Live Runtime")
        case .inventory: HerdwayL10n.string("Inventory")
        case .agents: HerdwayL10n.string("Agents")
        }
    }

    var symbol: String {
        switch self {
        case .overview: "house"
        case .doctor: "stethoscope"
        case .projects: "folder"
        case .sessions: "bubble.left.and.bubble.right"
        case .runtime: "waveform.path.ecg"
        case .inventory: "shippingbox"
        case .agents: "person.2"
        }
    }


}

/// The six tables that used to be six sidebar rows.
enum InventoryTab: String, CaseIterable, Identifiable, Hashable, Codable {
    case skills, subagents, mcp, rules, hooks, plugins

    var id: String { rawValue }

    var title: String {
        switch self {
        case .skills: HerdwayL10n.string("Skills")
        case .subagents: HerdwayL10n.string("Sub-Agents")
        case .mcp: HerdwayL10n.string("MCP Servers")
        case .rules: HerdwayL10n.string("Rules & Commands")
        case .hooks: HerdwayL10n.string("Hooks")
        case .plugins: HerdwayL10n.string("Plugins")
        }
    }

    /// The Inventory search field's prompt while this tab is showing.
    var searchPrompt: String {
        switch self {
        case .skills: HerdwayL10n.string("Search skills")
        case .subagents: HerdwayL10n.string("Search sub-agents")
        case .mcp: HerdwayL10n.string("Search servers")
        case .rules: HerdwayL10n.string("Search rules and commands")
        case .hooks: HerdwayL10n.string("Search hooks and sources")
        case .plugins: HerdwayL10n.string("Search plugins")
        }
    }

    var subtitle: String {
        switch self {
        case .skills: HerdwayL10n.string("Explore what your agents can do")
        case .subagents: HerdwayL10n.string("Specialists your agents can call on")
        case .mcp: HerdwayL10n.string("Connections, tools, and server performance")
        case .rules: HerdwayL10n.string("Instructions and shortcuts that shape your work")
        case .hooks: HerdwayL10n.string("Automation around every agent action")
        case .plugins: HerdwayL10n.string("Extensions that bring it all together")
        }
    }

    var symbol: String {
        switch self {
        case .skills: "sparkles.rectangle.stack"
        case .subagents: "person.2.badge.gearshape"
        case .mcp: "server.rack"
        case .rules: "text.book.closed"
        case .hooks: "link"
        case .plugins: "puzzlepiece.extension"
        }
    }
}

enum AgentsTab: String, CaseIterable, Identifiable, Hashable, Codable {
    case installed, switches

    var id: String { rawValue }
    var title: String { self == .installed ? HerdwayL10n.string("Installed") : HerdwayL10n.string("Switches") }
    var subtitle: String {
        self == .installed ? HerdwayL10n.string("Installations, versions, and configuration")
                           : HerdwayL10n.string("Compare configured and effective settings")
    }
    var symbol: String { self == .installed ? "cpu" : "slider.horizontal.3" }
}

/// One place the app can be sent to: a section, and where inside it.
///
/// ⌘K, the `-herdway.launchSection` argument and the restored window selection all speak this, so a name that
/// used to be a sidebar row — "hooks", "switches" — still lands where it always did.
struct NavDestination: Identifiable, Hashable, Sendable {
    var section: SidebarSection
    var inventoryTab: InventoryTab?
    var agentsTab: AgentsTab?

    var id: String {
        if let inventoryTab { return "inventory/\(inventoryTab.rawValue)" }
        if let agentsTab, agentsTab != .installed { return "agents/\(agentsTab.rawValue)" }
        return section.rawValue
    }

    var title: String { inventoryTab?.title ?? (agentsTab == .switches ? AgentsTab.switches.title : section.title) }
    var subtitle: String {
        inventoryTab?.subtitle ?? (agentsTab == .switches ? AgentsTab.switches.subtitle : section.subtitle)
    }
    var symbol: String { inventoryTab?.symbol ?? (agentsTab == .switches ? AgentsTab.switches.symbol : section.symbol) }

    static func inventory(_ tab: InventoryTab) -> NavDestination { NavDestination(section: .inventory, inventoryTab: tab) }
    static let switchesTab = NavDestination(section: .agents, agentsTab: .switches)

    /// Every destination ⌘K can offer: the seven sections, the six inventory tabs and the Switches tab.
    static let all: [NavDestination] =
        SidebarSection.allCases.map { NavDestination(section: $0) }
        + InventoryTab.allCases.map { NavDestination.inventory($0) }
        + [switchesTab]

    /// The chord that reaches this destination, printed on the palette row that offers it.
    ///
    /// Computed from the section rather than stored, so `all` is the same fourteen values it was: a stored
    /// field would change every `NavDestination` an existing test constructs. Only the seven sidebar rows have
    /// one — an inventory tab is reached through Inventory, and the palette row says so by staying blank.
    var shortcutLabel: String? {
        guard inventoryTab == nil, agentsTab == nil, let key = section.shortcutLabel else { return nil }
        return section == .overview ? "\(key) · \(HerdwayShortcut.backToOverview.label)" : key
    }

    /// Familiar names for technical destinations, so a search says what you want rather than what it is called.
    var aliases: String {
        if let inventoryTab {
            switch inventoryTab {
            case .mcp: return "bench benchmark connections servers mcptare"
            case .rules: return "commands instructions claude.md agents.md prompts"
            case .skills: return "abilities"
            default: return ""
            }
        }
        if agentsTab == .switches { return "settings effective configured reasoning effort model" }
        switch section {
        case .doctor: return "health findings fixes cleanup disk"
        case .projects: return "workspaces folders memory memopier"
        case .runtime: return "live processes memory cpu"
        case .overview: return "home dashboard quota limits quotapier"
        case .inventory: return "installed everything catalogue"
        default: return ""
        }
    }

    /// Search all words, over every destination — including the six that are no longer sidebar rows.
    static func matching(_ query: String) -> [NavDestination] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return all.filter { d in
            let text = "\(d.title) \(d.subtitle) \(d.aliases)"
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    /// The one name table. It accepts every name the thirteen-section build accepted, which is what keeps
    /// `-herdway.launchSection hooks`, and a restored window that remembers "switches", working.
    static func resolve(_ raw: String) -> NavDestination? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let tab = InventoryTab(rawValue: key) { return .inventory(tab) }
        if key == "switches" { return switchesTab }
        if let section = SidebarSection(rawValue: key) { return NavDestination(section: section) }
        return nil
    }
}
// MARK: - One record, where its switch lives

extension InventoryLink {
    /// The Inventory tab that lists the record.
    var tab: InventoryTab {
        switch self {
        case .skill: .skills
        case .command, .instructionFile: .rules
        case .mcpServer: .mcp
        case .subagent: .subagents
        case .hooks: .hooks
        }
    }

    /// Whether the record is still in `inventory`. A forecast is computed a phase after the inventory it names,
    /// so for the seconds between a rescan's two phases a link can name a row the tables no longer hold, and a
    /// link that opens an empty inspector is worse than plain text.
    func isListed(in inventory: Inventory) -> Bool {
        switch self {
        case .skill(let id): inventory.skills.contains { $0.id == id }
        case .command(let id): inventory.commands.contains { $0.id == id }
        case .mcpServer(let id): inventory.mcpServers.contains { $0.id == id }
        case .subagent(let id): inventory.subagents.contains { $0.id == id }
        case .instructionFile(let id): inventory.instructionFiles.contains { $0.id == id }
        case .hooks: !inventory.hooks.isEmpty
        }
    }
}

extension AppModel {
    /// Opens a record in its Inventory tab, selected, with its inspector — where its enable and disable controls
    /// already are, so nothing that links here needs a switch of its own.
    ///
    /// The route the ⌘K palette takes for a skill or a server (`ContentView.perform`): the section's request,
    /// consumed and cleared by the table that shows the record, and the tab as a destination. The palette applies
    /// the destination to its own window directly; from inside a section the request goes through `navigate`, as
    /// the Overview's agent cards do.
    func open(_ link: InventoryLink) {
        switch link {
        case .skill(let id): skillRequest = id
        case .command(let id): commandRequest = id
        case .mcpServer(let id): serverRequest = id
        case .subagent(let id): subagentRequest = id
        case .instructionFile(let id): instructionRequest = id
        case .hooks: revealCapability(.hooks)
        }
        navigate(to: .inventory(link.tab))
    }
}

// MARK: - Keyboard

extension SidebarSection {
    /// The number key that selects this row: its position in `allCases`, which is the sidebar order.
    ///
    /// One source for the menu item and for the label the ⌘K palette prints beside the row, so a reordered
    /// sidebar cannot end up with a palette naming the wrong key. Nil past the ninth row: ⌘10 is not a chord.
    var shortcutNumber: Int? {
        guard let i = SidebarSection.allCases.firstIndex(of: self), i < 9 else { return nil }
        return i + 1
    }
    var shortcutKey: KeyEquivalent? { shortcutNumber.map { KeyEquivalent(Character("\($0)")) } }
    var shortcutLabel: String? { shortcutNumber.map { "⌘\($0)" } }
}

/// A chord Herdway answers, as data.
///
/// The menu items in `HerdwayCommands`, the labels on the ⌘K palette's rows and the hints under its list are
/// all built from this one list, and the tests drive `perform(on:)` for each case — which is the whole of what
/// the menu item does, so a key that stops working cannot pass them.
///
/// None of these collides with a chord this app already answers (⌘K, ⌘R, ⌘, for Settings, Escape in the
/// palette), and ⌘1–⌘7 and ⌥⌘← are not bound by AppKit's standard menus in a document-less app. ⌘F is the
/// exception: what it shares the menu bar with is set out where its item is built, in `HerdwayCommands`.
enum HerdwayShortcut: Hashable, Sendable, Identifiable {
    /// ⌘1–⌘7 — the sidebar rows, in the order they are drawn.
    case section(SidebarSection)
    /// ⌥⌘← — back to the first screen from wherever you are.
    case backToOverview
    /// ⌘F — the search field of the section you are looking at.
    case findInSection

    /// Every chord T27 adds, in the order the palette prints them.
    static let all: [HerdwayShortcut] =
        SidebarSection.allCases.filter { $0.shortcutKey != nil }.map(HerdwayShortcut.section)
        + [.backToOverview, .findInSection]

    var id: String {
        switch self {
        case .section(let section): "section/\(section.rawValue)"
        case .backToOverview: "back-to-overview"
        case .findInSection: "find-in-section"
        }
    }

    /// The menu item's title. A section's own name, so the Go menu reads as the sidebar does.
    var title: String {
        switch self {
        case .section(let section): section.title
        case .backToOverview: HerdwayL10n.string("Back to Overview")
        case .findInSection: HerdwayL10n.string("Find in This Section")
        }
    }

    var shortcut: KeyboardShortcut? {
        switch self {
        case .section(let section): section.shortcutKey.map { KeyboardShortcut($0, modifiers: .command) }
        case .backToOverview: KeyboardShortcut(.leftArrow, modifiers: [.command, .option])
        case .findInSection: KeyboardShortcut("f", modifiers: .command)
        }
    }

    /// How the chord is written on screen.
    var label: String {
        switch self {
        case .section(let section): section.shortcutLabel ?? ""
        case .backToOverview: "⌥⌘←"
        case .findInSection: "⌘F"
        }
    }

    /// What the palette says the chord does, under its list.
    var hint: String {
        switch self {
        case .section(let section): section.title
        case .backToOverview: HerdwayL10n.string("back to the Overview")
        case .findInSection: HerdwayL10n.string("search this section")
        }
    }

    /// The line the ⌘K palette prints under its list.
    ///
    /// The seven section keys are given as a range — each row in the list already carries its own — and the
    /// two chords that belong to no row are named in full. A key that exists only in a menu you have to open
    /// is a key nobody finds, and until this round the app's two chords were documented in the README alone.
    static var paletteHints: String {
        let numbered = all.compactMap { shortcut -> String? in
            if case .section = shortcut { return shortcut.label } else { return nil }
        }
        var parts: [String] = []
        if let first = numbered.first, let last = numbered.last {
            parts.append(first == last ? "\(first) \(SidebarSection.overview.title)" : HerdwayL10n.format("%@–%@ sidebar rows", first, last))
        }
        parts += all.compactMap { shortcut -> String? in
            if case .section = shortcut { return nil }
            return "\(shortcut.label) \(shortcut.hint)"
        }
        return parts.joined(separator: "   ")
    }

    @MainActor func perform(on model: AppModel) {
        switch self {
        case .section(let section):
            // Reselecting the visible section does not change SceneStorage, so ContentView's
            // onChange cannot dismiss the palette for this command.
            model.showQuickNavigation = false
            model.navigate(to: section)
        case .backToOverview:
            model.showQuickNavigation = false
            model.navigate(to: .overview)
        case .findInSection: SearchFocus.shared.request()
        }
    }
}

/// Where ⌘F is delivered.
///
/// A `.searchable` field has no address of its own: each of the eight views that has one owns a private
/// `@State` string. The chord raises a counter here and `herdwaySearchable` focuses the field when it changes,
/// using SwiftUI on macOS 15+ and the native toolbar search item on earlier releases.
/// Sessions listens to the same request with its visible in-page field. Together they cover Doctor, Projects,
/// Sessions, Skills, Sub-Agents, MCP Servers, Rules & Commands and Plugins — which is what
/// makes the menu item honest: a section without a search field is a section the chord has nothing to do on,
/// and there is no such section that also has one.
@MainActor final class SearchFocus: ObservableObject {
    static let shared = SearchFocus()
    /// Monotonic: the value carries no meaning, only the fact that it changed since the last render.
    @Published private(set) var requests = 0
    func request() { requests &+= 1 }
}
