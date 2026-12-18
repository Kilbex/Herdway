import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

/// Regressions for T27 of `docs/PRIORITIES-5.md`: the tables open on the rows that matter, the Sessions
/// coverage strip is two lines, and the sidebar has keys.
///
/// Every fixture here is built in memory. Nothing reads the user's home or the repository's own sources: an
/// unguarded read from the test host stalls the whole suite behind a macOS folder-consent dialog.

// MARK: - (1) The tables open on the rows that matter

/// Ordering by usage count descending keeps invoked skills on the first screen regardless of alphabetical
/// name prefixes.
@Suite(.sandboxedWrites)
@MainActor
struct TableDefaultOrderTests {

    private func skill(_ name: String, usage: Int) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: "d", whenToUse: nil, path: "/tmp/herdway-t27/\(name)",
                    skillFilePath: "/tmp/herdway-t27/\(name)/SKILL.md", directoryBytes: 0, fileCount: 1,
                    skillFileBytes: 0, bodyTokensEstimate: 0, descriptionTokensEstimate: 0, frontmatter: [:],
                    disableModelInvocation: false, userInvocable: true, allowedTools: [], model: nil,
                    contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false,
                    symlinkTarget: nil, isGitRepo: false, gitRemote: nil, hasHashManifest: false,
                    contentHash: "h-\(name)", modified: nil, usageCount: usage, lastUsed: nil,
                    enabledState: .enabled, issues: [], security: SecuritySummary(), frontmatterError: nil)
    }

    private func subAgent(_ name: String, runs: Int) -> SubAgentRecord {
        SubAgentRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name,
                       description: "d", path: "/tmp/herdway-t27/\(name).md", tools: [], disallowedTools: [],
                       model: nil, permissionMode: nil, maxTurns: nil, skills: [], memory: nil, effort: nil,
                       color: nil, background: nil, isolation: nil, mcpServerCount: 0, hookCount: 0, mode: nil,
                       disabled: false, bodyBytes: 0, tokensEstimate: 0, descriptionTokensEstimate: 0,
                       modified: nil, usageCount: runs, lastUsed: nil, isValid: true, skipReason: nil,
                       extras: [:], security: SecuritySummary())
    }

    private func server(_ name: String, calls: Int) -> MCPServerRecord {
        MCPServerRecord(agent: .codex, scope: .user, projectPath: nil, pluginId: nil, name: name,
                        transport: .stdio, command: "node", args: [], envKeys: [], unresolvedEnvVars: [],
                        url: nil, headerKeys: [], enabled: true, enabledReason: nil,
                        sourceFile: "/tmp/herdway-t27/config.toml", startupTimeoutSec: nil, toolTimeoutSec: nil,
                        toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true,
                        usageCount: calls, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// The default is Used descending; equal counts read alphabetically.
    @Test func skillsOpenOnUsedDescendingThenName() {
        let fixtures = [skill("zeta", usage: 0), skill("alpha", usage: 0), skill("gamma", usage: 5),
                        skill("beta", usage: 5), skill("delta", usage: 2)]
        let order = SkillsView.ordered(fixtures, using: SkillsView.defaultSortOrder).map(\.primary.name)
        #expect(order == ["beta", "gamma", "delta", "alpha", "zeta"])
        #expect(SkillsView.defaultSortOrder[0].keyPath == \SkillGroup.usageCount)
        #expect(SkillsView.defaultSortOrder[0].order == .reverse)
    }

    /// The acceptance: "the first 22 Skills rows at 1440 × 900 include every skill with a non-zero Used
    /// count". 66 rows, three of them used, named so that the alphabet puts them last — which is what the
    /// order has to survive, since on this Mac the alphabet happens to be kind.
    @Test func everySkillWithACountIsOnTheFirstScreen() {
        var fixtures = (1...63).map { skill(String(format: "a-skill-%02d", $0), usage: 0) }
        fixtures += [skill("z-used-most", usage: 9), skill("z-used-some", usage: 4), skill("z-used-once", usage: 1)]

        let opened = SkillsView.ordered(fixtures, using: SkillsView.defaultSortOrder).map(\.primary.name)
        let used = Set(["z-used-most", "z-used-some", "z-used-once"])
        #expect(opened.count == 66)
        #expect(used.isSubset(of: Set(opened.prefix(22))))
        #expect(Array(opened.prefix(3)) == ["z-used-most", "z-used-some", "z-used-once"])

        // The order that was there before: the same three rows are past the first screen entirely.
        let alphabetical = SkillsView.ordered(fixtures, using: [KeyPathComparator(\SkillGroup.primary.name)])
        #expect(Set(alphabetical.prefix(22).map(\.primary.name)).isDisjoint(with: used))
    }

    /// A header click replaces the whole comparator array, so the second key cannot live in it. Fed in
    /// reverse-name order under a comparator whose values are all equal, the rows still come out by name.
    @Test func theNameTiebreakSurvivesAHeaderClick() {
        let fixtures = ["delta", "charlie", "bravo", "alpha"].map { skill($0, usage: 3) }
        let clicked = SkillsView.ordered(fixtures, using: [KeyPathComparator(\SkillGroup.directoryBytes)])
        #expect(clicked.map(\.primary.name) == ["alpha", "bravo", "charlie", "delta"])
    }

    /// Sub-agents and MCP servers get the same default, against their own usage column.
    @Test func subAgentsAndServersOpenOnTheirUsageColumn() {
        #expect(SubAgentsView.defaultSortOrder[0].keyPath == \SubAgentRecord.usageCount)
        #expect(SubAgentsView.defaultSortOrder[0].order == .reverse)
        #expect(MCPView.defaultSortOrder[0].keyPath == \MCPServerRecord.usageCount)
        #expect(MCPView.defaultSortOrder[0].order == .reverse)

        let agents = [subAgent("zeta", runs: 0), subAgent("explorer", runs: 61), subAgent("alpha", runs: 0),
                      subAgent("general-purpose", runs: 73)]
        #expect(SubAgentsView.ordered(agents, using: SubAgentsView.defaultSortOrder).map(\.name)
                == ["general-purpose", "explorer", "alpha", "zeta"])

        let servers = [server("zeta", calls: 0), server("codex_app", calls: 8), server("alpha", calls: 0),
                       server("cua_repl", calls: 295)]
        #expect(MCPView.ordered(servers, using: MCPView.defaultSortOrder).map(\.name)
                == ["cua_repl", "codex_app", "alpha", "zeta"])
    }

    /// The header sentence describes the order on screen, and stops describing it the moment it changes.
    @Test func theHeaderSentenceOnlyClaimsTheOrderItIsIn() {
        #expect(SkillTableCopy.invoked(used: 3, total: 66, folders: 66, usedFirst: true)
                == "Most used first · 3 of 66 with recorded use")
        #expect(SkillTableCopy.invoked(used: 3, total: 66, folders: 71, usedFirst: true)
                == "Most used first · 3 of 66 with recorded use · 71 folders")
        #expect(SkillTableCopy.invoked(used: 3, total: 66, folders: 66, usedFirst: false)
                == "3 of 66 with recorded use")
        // Nothing has been invoked: there is no set at the top to point at.
        #expect(SkillTableCopy.invoked(used: 0, total: 66, folders: 66, usedFirst: true)
                == "0 of 66 with recorded use")
    }
}

// MARK: - (2) The coverage strip is two lines

/// This Mac's own coverage, from the cached index: Claude 345 files and 1,388 spawned runs over a 30-day
/// store, Codex 652 and 972 over 355 days, and Antigravity, OpenCode and Copilot with a store and nothing inside
/// the 90-day window — one of them carrying the sentence that used to wrap the strip on its own.
@Suite(.sandboxedWrites, .serialized)
@MainActor
struct SessionCoverageStripTests {

    private func depth(_ agent: AgentKind, records: Int, store: Int?, detail: String) -> HistoryCoverage.AgentDepth {
        HistoryCoverage.AgentDepth(agent: agent, days: store.map { min($0, 90) }, retentionDays: nil,
                                   retentionSource: nil, retentionIsDefault: false, records: records,
                                   storeDepthDays: store, recordsOutsideWindow: 0, recordsPartiallyRead: 0,
                                   label: store.map { "\($0) days" } ?? "nothing Herdway can date",
                                   shortLabel: store.map { "\($0) days" } ?? "nothing Herdway can date",
                                   coverageLabel: records > 0 ? "covers all 90 days" : "nothing in the window",
                                   detail: detail)
    }

    private var coverage: [AgentKind: SessionCoverage] {
        [.claude: SessionCoverage(filesSeen: 345, filesIndexed: 345, childFilesSeen: 1_388,
                                  childFilesIndexed: 1_388, retentionDays: 30),
         .codex: SessionCoverage(filesSeen: 1_624, filesIndexed: 652, childFilesSeen: 972,
                                 childFilesIndexed: 972, recordsOutsideWindow: 675, recordsPartiallyRead: 1_243),
         .antigravity: SessionCoverage(recordsOutsideWindow: 174),
         .opencode: SessionCoverage(),
         .copilot: SessionCoverage(note: "45 sessions in the store, none inside the last 90 days",
                                   recordsOutsideWindow: 45)]
    }

    private var history: HistoryCoverage {
        HistoryCoverage(requestedDays: 90,
                        agents: [depth(.claude, records: 345, store: 30,
                                       detail: "Claude Code's oldest record on disk is 30 days old. It keeps its history for 30 days by default (`cleanupPeriodDays` is not set), so of the 90 days the window asks for, 60 are already gone."),
                                 depth(.codex, records: 652, store: 355,
                                       detail: "Codex's oldest record on disk is 355 days old."),
                                 depth(.antigravity, records: 0, store: 289,
                                       detail: "Antigravity's oldest record on disk is 289 days old. No Antigravity record falls inside the last 90 days."),
                                 depth(.opencode, records: 0, store: nil,
                                       detail: "Nothing in OpenCode's store carries a date Herdway can read."),
                                 depth(.copilot, records: 0, store: 125,
                                       detail: "Copilot CLI's oldest record on disk is 125 days old. No Copilot CLI record falls inside the last 90 days.")],
                        commonDays: 90, commonStart: Date(timeIntervalSince1970: 1_780_272_000))
    }

    /// One line per agent with records, and the other three named once.
    @Test func theStripIsOneLinePerAgentAndOneForTheRest() {
        let strip = SessionCoverageCopy.strip(coverage: coverage, history: history)
        #expect(strip.agents.map(\.agent) == [.claude, .codex])
        #expect(strip.agents[0].text == "345 indexed · 30 d on disk · +\(1_388.formatted()) spawned")
        #expect(strip.agents[1].text == "652 indexed · 355 d on disk · +972 spawned")
        #expect(strip.quiet == "Ag, Oc, Cp: nothing in the window")
        // No line wraps, whatever the width: each is one line by construction.
        for line in strip.agents { #expect(!line.text.contains("\n")) }
        #expect(!(strip.quiet ?? "").contains("\n"))
    }

    /// The clauses that used to wrap are on the hover, not gone.
    @Test func theWrappedDetailMovedToTheHover() {
        let strip = SessionCoverageCopy.strip(coverage: coverage, history: history)
        let claude = strip.agents[0]
        #expect(claude.help.contains("keeps its history for 30 days"))
        #expect(!claude.text.contains("keeps its history"))
        #expect(strip.quietHelp.contains("45 sessions in the store, none inside the last 90 days"))
        #expect(strip.quietHelp.contains("Copilot CLI:"))
        #expect(!(strip.quiet ?? "").contains("45 sessions"))
    }

    /// An agent whose store carries no date says so rather than printing a depth it does not have, and one
    /// Herdway has never seen a coverage entry for is not in the strip at all.
    @Test func anUndatedStoreAndAnAbsentAgent() {
        let strip = SessionCoverageCopy.strip(
            coverage: [.claude: SessionCoverage(filesSeen: 4, filesIndexed: 4)],
            history: HistoryCoverage(requestedDays: 90,
                                     agents: [depth(.claude, records: 4, store: nil, detail: "No dates.")],
                                     commonDays: 90, commonStart: Date(timeIntervalSince1970: 1_780_272_000)))
        #expect(strip.agents.map(\.text) == ["4 indexed · no dates"])
        #expect(strip.quiet == nil)
        #expect(!strip.agents.contains { $0.agent == .cursor })
    }

    /// The pane at the narrowest window — 1,040 pt less the sidebar — inside the page's two gutters.
    static let narrowestStatusWidth: CGFloat = 808 - 2 * Metrics.pagePadding

    /// The acceptance: the status line under the Sessions filters is one line at the narrowest window, with or without
    /// the agents that have nothing in the window. The per-agent coverage that used to make it two or three lines is in
    /// the Coverage popover; a line that wrapped would push the table down as the window narrowed.
    @Test func theStatusLineIsOneLineAtTheNarrowestWindow() {
        let strip = SessionCoverageCopy.strip(coverage: coverage, history: history)
        #expect(strip.quiet != nil, "the fixture is meant to carry a quiet line")
        for showsQuiet in [false, true] {
            let line = SessionStatusLine(strip: strip, showsQuiet: showsQuiet,
                                         windowLine: "Window asked for: last 90 days · 345 shown · ⊕ includes spawned runs",
                                         showsCostLegend: true, vendorTotals: true)
            let height = self.height(of: line, width: Self.narrowestStatusWidth)
            #expect(height > 8, "the status line did not lay out at all (\(height) pt)")
            #expect(height < 22, "the status line is taller than one line at the narrowest window (\(height) pt)")
        }
    }

    /// And it stays one line when every agent has records: their lines are in the popover, not on the page.
    @Test func aSixthAgentWithRecordsDoesNotMakeItTaller() {
        var full: [AgentKind: SessionCoverage] = [:]
        var depths: [HistoryCoverage.AgentDepth] = []
        for agent in AgentKind.allCases {
            full[agent] = SessionCoverage(filesSeen: 652, filesIndexed: 652, childFilesSeen: 972, childFilesIndexed: 972)
            depths.append(depth(agent, records: 652, store: 355, detail: "\(agent.displayName)'s oldest record on disk is 355 days old."))
        }
        let strip = SessionCoverageCopy.strip(coverage: full,
                                              history: HistoryCoverage(requestedDays: 90, agents: depths, commonDays: 90,
                                                                       commonStart: Date(timeIntervalSince1970: 1_780_272_000)))
        #expect(strip.agents.count == 6)
        #expect(strip.quiet == nil)
        let height = self.height(of: SessionStatusLine(strip: strip, showsQuiet: false,
                                                       windowLine: "Window asked for: last 90 days · 3,912 shown · ⊕ includes spawned runs",
                                                       showsCostLegend: true, vendorTotals: true),
                                 width: Self.narrowestStatusWidth)
        #expect(height > 8, "the status line did not lay out at all (\(height) pt)")
        #expect(height < 22, "six agents with records made the status line taller than one line (\(height) pt)")
    }

    /// The popover behind Coverage says every agent's line and the quiet one, each with the sentences that explain it.
    @Test func theCoveragePopoverListsEveryAgentAndTheQuietOnes() {
        let strip = SessionCoverageCopy.strip(coverage: coverage, history: history)
        let host = NSHostingView(rootView: SessionCoverageDetails(strip: strip, showsQuiet: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let words = AXTree.words(in: host).joined(separator: "\n")
        for line in strip.agents { #expect(words.contains(line.text), "\(line.agent) is missing from the popover") }
        #expect(words.contains(strip.quiet ?? "—"), "the agents with nothing in the window are missing from the popover")
        #expect(words.contains("keeps its history for 30 days"), "the sentence that explains Claude Code's depth is missing")
    }

    /// The round-5 rule: the quiet line asserts that three agents hold nothing, so it may not be drawn while
    /// the session phase is still running and the coverage map is empty.
    @Test func theQuietLineWaitsForTheSessionPhase() {
        let model = AppModel()
        let empty = SessionCoverageCopy.strip(coverage: [:], history: HistoryCoverage(requestedDays: 90, agents: [],
                                                                                      commonDays: 90, commonStart: Date()))
        #expect(model.state(.sessions, hasValue: !empty.agents.isEmpty) == .scanning)
        model.lastRefresh = Date()
        model.noteLandedForTesting(.sessions)
        let strip = SessionCoverageCopy.strip(coverage: coverage, history: history)
        #expect(model.state(.sessions, hasValue: !strip.agents.isEmpty) == .value)
    }

    /// Height at a fixed width, the way `WorkspaceLayoutTests` measures: in a real window, through auto
    /// layout, so the value is AppKit's and not an estimate.
    private func height(of view: some View, width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 240))
        window.contentView = container
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        return host.frame.height
    }
}

// MARK: - (3) Keys

/// ⌘1–⌘7, ⌘F and ⌥⌘←, each asserted through the same value the menu item is built from, and each listed
/// somewhere in the ⌘K palette.
@Suite(.sandboxedWrites)
@MainActor
struct KeyboardShortcutTests {

    @Test func thereAreNineChordsAndTheyAreTheSevenRowsPlusTwo() {
        #expect(HerdwayShortcut.all.count == 9)
        #expect(SidebarSection.allCases.compactMap(\.shortcutLabel) == ["⌘1", "⌘2", "⌘3", "⌘4", "⌘5", "⌘6", "⌘7"])
        #expect(SidebarSection.allCases == [.overview, .doctor, .projects, .sessions, .runtime, .inventory, .agents])
    }

    /// One per key: the chord selects its row, and nothing else.
    @Test(arguments: SidebarSection.allCases)
    func eachNumberKeySelectsItsSidebarRow(_ section: SidebarSection) {
        let model = AppModel()
        let shortcut = HerdwayShortcut.section(section)
        let index = SidebarSection.allCases.firstIndex(of: section) ?? 0
        #expect(shortcut.shortcut?.key.character == Character("\(index + 1)"))
        #expect(shortcut.shortcut?.modifiers == EventModifiers.command)
        #expect(shortcut.label == "⌘\(index + 1)")
        shortcut.perform(on: model)
        #expect(model.sectionRequest == section)
        #expect(model.inventoryTabRequest == nil)
        #expect(model.agentsTabRequest == nil)
    }

    @Test func optionCommandLeftReturnsToTheOverview() {
        let model = AppModel()
        model.navigate(to: .runtime)
        model.sectionRequest = nil                       // as `ContentView` consumes it
        HerdwayShortcut.backToOverview.perform(on: model)
        #expect(model.sectionRequest == .overview)
        let optionCommand: EventModifiers = [.command, .option]
        #expect(HerdwayShortcut.backToOverview.shortcut?.key.character == KeyEquivalent.leftArrow.character)
        #expect(HerdwayShortcut.backToOverview.shortcut?.modifiers == optionCommand)
    }

    @Test func reselectingTheCurrentSectionClosesThePalette() {
        let model = AppModel()
        for section in SidebarSection.allCases {
            model.sectionRequest = section
            model.showQuickNavigation = true
            HerdwayShortcut.section(section).perform(on: model)
            #expect(model.sectionRequest == section)
            #expect(!model.showQuickNavigation)
        }
        model.sectionRequest = .overview
        model.showQuickNavigation = true
        HerdwayShortcut.backToOverview.perform(on: model)
        #expect(model.sectionRequest == .overview)
        #expect(!model.showQuickNavigation)
    }

    /// ⌘F asks whichever section is on screen for its search field, and navigates nowhere.
    @Test func commandFAsksTheSearchFieldForFocus() {
        let model = AppModel()
        let before = SearchFocus.shared.requests
        HerdwayShortcut.findInSection.perform(on: model)
        #expect(SearchFocus.shared.requests == before + 1)
        #expect(model.sectionRequest == nil)
        #expect(HerdwayShortcut.findInSection.shortcut?.key.character == Character("f"))
        #expect(HerdwayShortcut.findInSection.shortcut?.modifiers == EventModifiers.command)
    }

    /// No chord is claimed twice, and none of them is one the app already answers (⌘K, ⌘R).
    @Test func noChordIsClaimedTwice() {
        let chords = HerdwayShortcut.all.compactMap(\.shortcut).map { "\($0.modifiers.rawValue)|\($0.key.character)" }
        #expect(chords.count == 9)
        #expect(Set(chords).count == chords.count)
        let command = EventModifiers.command.rawValue
        #expect(!chords.contains("\(command)|k"))
        #expect(!chords.contains("\(command)|r"))
    }

    /// The acceptance's other half: every one of them is findable in the ⌘K palette.
    @Test func thePaletteListsEveryChord() {
        let hints = HerdwayShortcut.paletteHints
        #expect(hints.contains("⌘1–⌘7 sidebar rows"))
        #expect(hints.contains("⌥⌘← back to the Overview"))
        #expect(hints.contains("⌘F search this section"))

        // And each of the seven rows carries its own key, without changing what `all` holds.
        #expect(NavDestination.all.count == 14)
        #expect(NavDestination.all.compactMap(\.shortcutLabel).count == 7)
        #expect(NavDestination(section: .overview).shortcutLabel == "⌘1 · ⌥⌘←")
        #expect(NavDestination(section: .agents).shortcutLabel == "⌘7")
        #expect(NavDestination.inventory(.hooks).shortcutLabel == nil)
        #expect(NavDestination.switchesTab.shortcutLabel == nil)
    }
}
