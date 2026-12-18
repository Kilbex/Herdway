import Foundation

/// One filtered answer per inventory tab. Counts, tables and inspectors otherwise resolve and filter
/// the same configuration several times in one update, including updates that only select a row.
@MainActor
final class CapabilityViewData {
    private struct Key: Equatable {
        let context: CapabilityContext
        let agent: AgentKind?
        let surface: CapabilityBrowserState.Surface
        let search: String
        let filter: CapabilityListFilter
        let scope: ConfigScope?
    }
    enum Rows {
        case skills([SkillRecord]), mcp([ResolvedMCP]), plugins([PluginRecord])
        case subagents([SubAgentRecord]), hooks([HookRecord])
        case rules([InstructionFileRecord], [CommandRecord])

        var count: Int {
            switch self {
            case .skills(let rows): rows.count
            case .mcp(let rows): rows.count
            case .plugins(let rows): rows.count
            case .subagents(let rows): rows.count
            case .hooks(let rows): rows.count
            case .rules(let files, let commands): files.count + commands.count
            }
        }
    }
    private struct Entry { let key: Key; let rows: Rows }
    private var revision: UInt64?
    private var entries: [InventoryTab: Entry] = [:]

    func rows(_ tab: InventoryTab, inventory: Inventory, revision: UInt64,
              browser: CapabilityBrowserState, context: CapabilityContext) -> Rows {
        if self.revision != revision {
            entries.removeAll(keepingCapacity: true)
            self.revision = revision
        }
        // Selection, route notices and another tab's search do not change these rows.
        let key = Key(context: context, agent: browser.agent,
                      surface: browser.agent == .antigravity ? browser.surface : .all,
                      search: browser.search(tab),
                      filter: browser.filter(tab), scope: tab == .skills ? browser.skillScope : nil)
        if let entry = entries[tab], entry.key == key { return entry.rows }
        let rows: Rows
        switch tab {
        case .skills: rows = .skills(inventory.skillRows(browser: browser, context: context))
        case .mcp: rows = .mcp(inventory.mcpRows(browser: browser, context: context))
        case .plugins: rows = .plugins(inventory.pluginRows(browser: browser, context: context))
        case .subagents: rows = .subagents(inventory.subagentRows(browser: browser, context: context))
        case .hooks: rows = .hooks(inventory.hookRows(browser: browser, context: context))
        case .rules: rows = .rules(inventory.instructionRows(browser: browser, context: context),
                                  inventory.commandRows(browser: browser, context: context))
        }
        entries[tab] = Entry(key: key, rows: rows)
        return rows
    }
}
