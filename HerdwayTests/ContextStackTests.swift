import Testing
import SwiftUI
import AppKit
@testable import Herdway

// T78 · The context stack you can act on (EXPERIENCE_PLAN §5.6, §7.2). The pure seams first — which segments, in
// what order, how wide, where the marker stands, how the keyboard and the filter move, what VoiceOver reads — then
// the forecaster's links, the route a row opens its record by, and the page rendered in both appearances.

private enum StackFixture {
    static let project = "/fixture/atlas-web"

    static func item(_ category: ContextCategory, _ label: String, _ tokens: Int, path: String? = nil, note: String? = nil,
                     deferred: Bool = false, unknown: Bool = false, estimated: Bool = true, link: InventoryLink? = nil) -> ContextItem {
        ContextItem(category: category, label: label, tokens: tokens, bytes: 0, path: path, note: note, isEstimated: estimated,
                    deferred: deferred, tokensUnknown: unknown, link: link)
    }

    static func forecast(_ items: [ContextItem], measured: [Int] = [], agent: AgentKind = .claude, window: Int = 200_000,
                         culled: [String] = []) -> ContextForecast {
        ContextForecast(agent: agent, projectPath: project, items: items, contextWindow: window, measuredFirstTurn: measured,
                        culledSkills: culled, truncatedSkillDescriptions: [], skillListingChars: 0, skillListingBudgetChars: 0)
    }

    static let home = "/fixture/home"
    static let userClaudeMd = home + "/.claude/CLAUDE.md"
    static let projectClaudeMd = project + "/CLAUDE.md"
    static let testingRule = project + "/.claude/rules/testing.md"
    static let apiRule = project + "/.claude/rules/api.md"
    static let memory = home + "/.claude/projects/-fixture-atlas-web/memory/MEMORY.md"
    static let releaseTrain = "claude|user|/fixture/home/.claude/skills/release-train"
    static let reviewer = "claude|/fixture/atlas-web/.claude/agents/code-reviewer.md|code-reviewer"
    static let linear = "claude|user||/fixture/home/.claude.json|linear"
    static let grafana = "claude|user||/fixture/home/.claude.json|grafana"

    /// A Claude Code project on a working day: the calibrated baseline, three instruction files (one an `@import`
    /// the scan does not list), a rule that always loads and one that waits for its paths, the memory index, four
    /// listing entries (one dropped, one the bundled block), the roster, a server behind tool search with its names
    /// in context, a server nobody has benched, and a SessionStart hook. Twelve sessions measured above the stack.
    static var workingDay: ContextForecast {
        forecast([
            item(.systemPrompt, "Claude Code system prompt + built-in tools", 19_400, note: "Calibrated from 31 measured sessions (median residual)"),
            item(.instructions, "~/.claude/CLAUDE.md", 1_150, path: userClaudeMd, link: .instructionFile(userClaudeMd)),
            item(.instructions, "/fixture/atlas-web/CLAUDE.md", 2_300, path: projectClaudeMd, link: .instructionFile(projectClaudeMd)),
            item(.instructions, "@docs/architecture.md", 640, path: project + "/docs/architecture.md", note: "Imported by CLAUDE.md"),
            item(.rules, "/fixture/atlas-web/.claude/rules/testing.md", 380, path: testingRule, link: .instructionFile(testingRule)),
            item(.rules, "/fixture/atlas-web/.claude/rules/api.md", 520, path: apiRule, note: "Only when editing src/api/**", deferred: true,
                 link: .instructionFile(apiRule)),
            item(.memory, "MEMORY.md (auto memory index)", 900, path: memory, note: "First 200 lines / 25 KB load every session",
                 link: .instructionFile(memory)),
            item(.skills, "release-train", 310, path: "/fixture/home/.claude/skills/release-train", link: .skill(releaseTrain)),
            item(.skills, "cohort-metrics", 180, path: "/fixture/home/.claude/skills/cohort-metrics",
                 note: "Description dropped by the listing budget (1% of the 200K context window; the most used keep theirs first)"),
            item(.skills, "pdf-tools", 120, path: "/fixture/home/.claude/skills/pdf-tools"),
            item(.skills, ClaudeSkillListing.bundledEntryName, 420, note: "Built into Claude Code; estimate"),
            item(.agents, "Built-in agents (Explore, Plan, general-purpose, …)", 650, note: "Roster lines Claude Code always includes"),
            item(.agents, "code-reviewer", 140, path: project + "/.claude/agents/code-reviewer.md", link: .subagent(reviewer)),
            item(.mcpTools, "linear (24 tools)", 2_400, path: home + "/.claude.json", note: "Deferred: loaded on demand by tool search",
                 deferred: true, link: .mcpServer(linear)),
            item(.mcpTools, "linear tool names", 328, path: home + "/.claude.json", note: "Names stay in context for tool search",
                 link: .mcpServer(linear)),
            item(.mcpTools, "grafana", 0, path: home + "/.claude.json", note: "Not measured yet: run MCP Bench", deferred: true,
                 unknown: true, link: .mcpServer(grafana)),
            item(.hooks, "1 SessionStart/UserPromptSubmit hook(s)", 0, note: "Injected output is only known at run time",
                 unknown: true, link: .hooks),
        ], measured: [28_700, 28_900, 29_100, 29_200, 29_400, 29_500, 29_700, 29_800, 30_100, 30_300, 30_600, 31_000],
           culled: ["cohort-metrics"])
    }
}

// MARK: - Segments, marker and remainder

@Suite struct ContextStackSegmentTests {
    /// Category order, whatever order the forecast lists its items in — the order the palette's colours were
    /// validated for — with the unattributed remainder last, and nothing that loads on demand in the bar.
    @Test func segmentsFollowTheCategoryOrderWithTheRemainderLast() {
        let stack = ContextStack(StackFixture.workingDay)
        #expect(stack.segments.map(\.part) == [.category(.systemPrompt), .category(.instructions), .category(.rules),
                                                .category(.memory), .category(.skills), .category(.agents),
                                                .category(.mcpTools), .category(.hooks), .unattributed])
        // Shuffled input, same stack.
        var shuffled = StackFixture.workingDay
        shuffled.items.reverse()
        #expect(ContextStack(shuffled).segments == stack.segments)

        // On-demand rows are not in the bar: Rules is the always-loaded rule alone, MCP the tool names alone.
        #expect(stack.segment(.category(.rules))?.tokens == 380)
        #expect(stack.segment(.category(.mcpTools))?.tokens == 328)
        #expect(stack.onDemand == 520 + 2_400)
        #expect(stack.onDemandUnsized == 1)
        #expect(stack.onDemandCaption == "≈2.9K+ on demand")
    }

    /// What the stack identifies is the forecast's own estimate, and "your setup" is the Overview's split of it.
    @Test func theStackAddsUpToTheForecastsOwnNumbers() {
        let forecast = StackFixture.workingDay
        let stack = ContextStack(forecast)
        #expect(stack.identified == forecast.estimatedTotal)
        #expect(stack.identified == 26_918)
        #expect(stack.setup == forecast.namedControllable)
        #expect(stack.measured == ContextStack.Measured(median: 29_600, sessions: 12))
        // The remainder is the Doctor's `unattributedStartup`, kept where it is positive.
        #expect(stack.segment(.unattributed)?.tokens == forecast.unattributedStartup)
        #expect(stack.segment(.unattributed)?.tokens == 2_682)
        #expect(stack.scale == 29_600)
        #expect(stack.overcount == nil)
    }

    /// No sessions: no marker, no remainder, and nothing standing in for either — absent, never zero.
    @Test func withoutSessionsTheMarkerIsAbsentNotZero() {
        var forecast = StackFixture.workingDay
        forecast.measuredFirstTurn = []
        let stack = ContextStack(forecast)
        #expect(stack.measured == nil)
        #expect(stack.segment(.unattributed) == nil)
        #expect(stack.scale == stack.identified)
        #expect(stack.markerX(in: stack.layout(width: 600)) == nil)
        #expect(stack.headline == "A session starts with ≈26.9K tokens; ≈7.5K of that is your setup")
        #expect(!stack.headline.contains(" 0 "))
        let rows = ContextStackInfo.rows(forecast: forecast, stack: stack)
        #expect(rows.first { $0.key == "Measured" }?.value == "no sessions with a first-turn count")
        #expect(!rows.contains { $0.value.hasPrefix("0") })
        // Where the marker would stand: words, no figure.
        #expect(!ContextStack.unmeasuredCaption.contains { $0.isNumber })
        #expect(!ContextStack.unmeasuredLabel.contains { $0.isNumber })
    }

    /// A median below the stack draws no negative band: the marker stands inside the segment that holds it.
    @Test func aMedianBelowTheStackStandsInsideIt() throws {
        let forecast = StackFixture.forecast([StackFixture.item(.systemPrompt, "system prompt", 20_000),
                                              StackFixture.item(.instructions, "CLAUDE.md", 10_000)], measured: [25_000])
        let stack = ContextStack(forecast)
        #expect(stack.segment(.unattributed) == nil)
        #expect(stack.overcount == 5_000)
        #expect(stack.scale == 30_000)
        let placements = stack.layout(width: 601.5, gap: 1.5, minimum: 4)
        #expect(placements.map(\.part) == [.category(.systemPrompt), .category(.instructions)])
        let instructions = try #require(placements.last)
        let x = try #require(stack.markerX(in: placements))
        // Half way along the instruction files: 5,000 of their 10,000.
        #expect(abs(x - (instructions.x + instructions.width / 2)) < 1e-9)
    }

    /// A median above the stack ends exactly where the remainder ends, at the bar's far edge.
    @Test func aMedianAboveTheStackEndsTheBar() throws {
        let stack = ContextStack(StackFixture.workingDay)
        let placements = stack.layout(width: 640)
        let last = try #require(placements.last)
        #expect(last.part == .unattributed)
        #expect(abs((stack.markerX(in: placements) ?? 0) - 640) < 1e-9)
    }

    /// The drawn segments fill the bar exactly; a sliver is widened to something you can point at, and what that
    /// costs is taken from the wider ones.
    @Test func theLayoutFillsTheBarAndKeepsSliversVisible() throws {
        let stack = ContextStack(StackFixture.workingDay)
        let placements = stack.layout(width: 640, gap: 1.5, minimum: 4)
        #expect(placements.count == 8, "the hook segment has no size and is not drawn")
        let last = try #require(placements.last)
        #expect(abs(last.x + last.width - 640) < 1e-9)
        for (a, b) in zip(placements, placements.dropFirst()) { #expect(abs(b.x - (a.x + a.width + 1.5)) < 1e-9) }

        let lopsided = ContextStack(StackFixture.forecast([StackFixture.item(.systemPrompt, "system prompt", 100_000),
                                                           StackFixture.item(.rules, "tiny.md", 10)]))
        let laid = lopsided.layout(width: 300, gap: 1.5, minimum: 4)
        #expect(laid[1].width == 4)
        #expect(abs(laid[0].width + laid[1].width - 298.5) < 1e-9)
        // Too narrow for every minimum: plain shares, still filling the bar.
        let narrow = lopsided.layout(width: 5, gap: 1.5, minimum: 4)
        #expect(abs(narrow[0].width + narrow[1].width - 3.5) < 1e-9)
        #expect(ContextStack(StackFixture.forecast([])).layout(width: 300).isEmpty)
    }

    /// A point along the bar names the segment under it; a point in a gap, the nearer one; outside, none.
    @Test func aPointNamesTheSegmentUnderIt() {
        let placements = [ContextStack.Placement(part: .category(.systemPrompt), x: 0, width: 100),
                          ContextStack.Placement(part: .category(.skills), x: 102, width: 50)]
        #expect(ContextStack.part(at: 50, in: placements) == .category(.systemPrompt))
        #expect(ContextStack.part(at: 100.5, in: placements) == .category(.systemPrompt))
        #expect(ContextStack.part(at: 101.6, in: placements) == .category(.skills))
        #expect(ContextStack.part(at: 151, in: placements) == .category(.skills))
        #expect(ContextStack.part(at: 153, in: placements) == nil)
        #expect(ContextStack.part(at: -1, in: placements) == nil)
        #expect(ContextStack.part(at: 10, in: []) == nil)
    }
}

// MARK: - Nothing unknown is drawn or written as zero

@Suite struct ContextStackUnknownTests {
    /// A category with no known size is listed with "—" and not drawn; one with some known and some unknown is a
    /// floor and says so with "+"; neither is ever "0".
    @Test func anUnknownSizeIsADashOrAPlusNeverZero() throws {
        let stack = ContextStack(StackFixture.forecast([
            StackFixture.item(.systemPrompt, "system prompt", 9_000),
            StackFixture.item(.mcpTools, "github (12 tools)", 1_200, link: .mcpServer("g")),
            StackFixture.item(.mcpTools, "grafana", 0, unknown: true, link: .mcpServer("x")),
            StackFixture.item(.hooks, "1 SessionStart/UserPromptSubmit hook(s)", 0, unknown: true),
        ], agent: .codex))
        let mcp = try #require(stack.segment(.category(.mcpTools)))
        let hooks = try #require(stack.segment(.category(.hooks)))
        #expect(mcp.unsized == 1 && mcp.isDrawn)
        #expect(hooks.unsized == 1 && !hooks.isDrawn)
        #expect(stack.figure(mcp) == "≈1.2K+")
        #expect(stack.figure(hooks) == "—")
        #expect(!stack.drawn.contains { $0.part == .category(.hooks) })
        for segment in stack.segments { #expect(stack.figure(segment) != "0" && stack.figure(segment) != "≈0") }
    }

    /// A category made only of real zeros — a skill Codex's budget left out, an empty CLAUDE.md — has nothing to draw
    /// and nothing unknown, so it is neither a segment nor a "—"; its rows are still in the list.
    @Test func aCategoryOfRealZerosIsListedNotDrawn() {
        let items = [StackFixture.item(.systemPrompt, "system prompt", 9_000),
                     StackFixture.item(.skills, "omitted-skill", 0, note: "Omitted: over the skills budget")]
        let stack = ContextStack(StackFixture.forecast(items, agent: .codex))
        #expect(stack.segment(.category(.skills)) == nil)
        #expect(ContextStack.rows(items, filter: nil).map(\.label) == ["system prompt", "omitted-skill"])
    }

    /// With nothing sized and nothing measured, the sentence does not invent a total.
    @Test func nothingSizedSaysSoRatherThanZero() {
        let stack = ContextStack(StackFixture.forecast([StackFixture.item(.hooks, "1 hook", 0, unknown: true)]))
        #expect(stack.headline == "Nothing loaded before the first prompt has a size yet")
        #expect(stack.drawn.isEmpty)
    }

    /// The sentence leads with the measurement and gives the setup's share only when it is a share.
    @Test func theHeadlineSaysMeasuredOrEstimatedAndAShareOnlyWhenItIsOne() {
        #expect(ContextStack(StackFixture.workingDay).headline == "Sessions start with 29.6K tokens; ≈7.5K of that is your setup")
        // A setup estimated above the measured start is not "of that".
        let over = ContextStack(StackFixture.forecast([StackFixture.item(.systemPrompt, "system prompt", 9_000),
                                                       StackFixture.item(.instructions, "CLAUDE.md", 30_000)], measured: [20_000]))
        #expect(over.headline == "Sessions start with 20.0K tokens")
        // Nothing of the user's named: the vendor's part alone.
        let bare = ContextStack(StackFixture.forecast([StackFixture.item(.systemPrompt, "system prompt", 23_000)], measured: [24_000]))
        #expect(bare.headline == "Sessions start with 24.0K tokens")
    }
}

// MARK: - Keyboard, filter, emphasis and rows

@Suite struct ContextStackInteractionTests {
    private let parts: [ContextStack.Part] = [.category(.systemPrompt), .category(.instructions), .category(.skills), .unattributed]

    /// Left and Right step along the drawn segments and stop at either end; from nothing, Right starts at the
    /// first and Left at the last.
    @Test func arrowKeysStepAlongTheSegmentsAndStopAtTheEnds() {
        #expect(ContextStack.moved(from: nil, by: 1, in: parts) == .category(.systemPrompt))
        #expect(ContextStack.moved(from: nil, by: -1, in: parts) == .unattributed)
        #expect(ContextStack.moved(from: .category(.systemPrompt), by: 1, in: parts) == .category(.instructions))
        #expect(ContextStack.moved(from: .category(.instructions), by: -1, in: parts) == .category(.systemPrompt))
        #expect(ContextStack.moved(from: .category(.systemPrompt), by: -1, in: parts) == .category(.systemPrompt))
        #expect(ContextStack.moved(from: .unattributed, by: 1, in: parts) == .unattributed)
        // A segment that is no longer drawn (another agent's stack) starts over rather than sticking.
        #expect(ContextStack.moved(from: .category(.hooks), by: 1, in: parts) == .category(.systemPrompt))
        #expect(ContextStack.moved(from: .category(.skills), by: 1, in: []) == nil)
        // Walking right visits every segment once, in order.
        var visited: [ContextStack.Part] = []
        var at: ContextStack.Part? = nil
        for _ in parts { at = ContextStack.moved(from: at, by: 1, in: parts); visited.append(at!) }
        #expect(visited == parts)
    }

    /// The first arrow lands on the filtered segment when there is one, whichever arrow it is; a filter the bar
    /// does not draw is no starting point. Once a segment is chosen the filter no longer matters.
    @Test func theFirstArrowLandsOnTheFilter() {
        #expect(ContextStack.moved(from: nil, by: 1, in: parts, filter: .skills) == .category(.skills))
        #expect(ContextStack.moved(from: nil, by: -1, in: parts, filter: .skills) == .category(.skills))
        #expect(ContextStack.moved(from: nil, by: 1, in: parts, filter: .hooks) == .category(.systemPrompt), "not drawn")
        #expect(ContextStack.moved(from: .category(.instructions), by: 1, in: parts, filter: .systemPrompt) == .category(.skills))
    }

    /// Activating a segment filters to it; activating it again removes the filter; another replaces it. The
    /// remainder has no rows, so it leaves the filter alone.
    @Test func activatingASegmentTogglesTheFilter() {
        #expect(ContextStack.toggled(nil, by: .category(.skills)) == .skills)
        #expect(ContextStack.toggled(.skills, by: .category(.skills)) == nil)
        #expect(ContextStack.toggled(.skills, by: .category(.rules)) == .rules)
        #expect(ContextStack.toggled(nil, by: .unattributed) == nil)
        #expect(ContextStack.toggled(.rules, by: .unattributed) == .rules)
    }

    /// The filter keeps one category's rows, on-demand ones included; without it every row is there.
    @Test func theFilterKeepsOneCategorysRows() {
        let items = StackFixture.workingDay.items
        #expect(ContextStack.rows(items, filter: nil).count == items.count)
        let rules = ContextStack.rows(items, filter: .rules)
        #expect(rules.map(\.path) == [StackFixture.testingRule, StackFixture.apiRule])
        // On demand outranks unsized: grafana's schemas wait for tool search, so it sits with them, after the sized one.
        #expect(ContextStack.rows(items, filter: .mcpTools).map(\.label) == ["linear tool names", "linear (24 tools)", "grafana"])
        #expect(ContextStack.rows(items, filter: .plugins).isEmpty)
    }

    /// Rows read startup first, largest first; then startup rows with no size; then what loads on demand. Equal
    /// sizes fall back to the label, so two renders never disagree.
    @Test func rowsReadStartupThenUnsizedThenOnDemand() {
        let rows = ContextStack.rows(StackFixture.workingDay.items, filter: nil)
        let rank = rows.map { $0.deferred ? 2 : $0.tokensUnknown ? 1 : 0 }
        #expect(rank == rank.sorted())
        #expect(rows.first?.category == .systemPrompt)
        #expect(rows.first { $0.tokensUnknown && !$0.deferred }?.category == .hooks)
        let tied = [StackFixture.item(.skills, "b", 10), StackFixture.item(.skills, "a", 10), StackFixture.item(.skills, "c", 30)]
        #expect(ContextStack.rows(tied, filter: nil).map(\.label) == ["c", "a", "b"])
        #expect(ContextStack.rows(tied.reversed(), filter: nil).map(\.label) == ["c", "a", "b"])
    }

    /// The pointer outranks the keyboard, which outranks the filter.
    @Test func thePointerLeadsThenTheKeyboardThenTheFilter() {
        #expect(ContextStack.lead(hovered: .category(.rules), focused: .category(.skills), filter: .memory) == .category(.rules))
        #expect(ContextStack.lead(hovered: nil, focused: .category(.skills), filter: .memory) == .category(.skills))
        #expect(ContextStack.lead(hovered: nil, focused: nil, filter: .memory) == .category(.memory))
        #expect(ContextStack.lead(hovered: nil, focused: nil, filter: nil) == nil)
    }

    /// Hovering a segment brings its rows forward by stepping the others back — but only when some of its rows are
    /// on screen. The remainder has none, and a category the filter hid has none showing.
    @Test func hoveringASegmentDimsTheOtherRowsOnlyWhenItsOwnAreShown() {
        let all = StackFixture.workingDay.items
        #expect(ContextStack.rowIsDimmed(.rules, lead: .category(.skills), visible: all))
        #expect(!ContextStack.rowIsDimmed(.skills, lead: .category(.skills), visible: all))
        #expect(!ContextStack.rowIsDimmed(.rules, lead: nil, visible: all))
        #expect(!ContextStack.rowIsDimmed(.rules, lead: .unattributed, visible: all))
        let onlyRules = ContextStack.rows(all, filter: .rules)
        #expect(!ContextStack.rowIsDimmed(.rules, lead: .category(.skills), visible: onlyRules))
    }
}

// MARK: - What VoiceOver reads

@Suite struct ContextStackVoiceOverTests {
    /// One sentence per segment: "<category>: ≈<tokens> tokens, estimated" — or "measured" — and the marker's.
    @Test func eachSegmentReadsItsCategoryItsTokensAndItsProvenance() throws {
        let stack = ContextStack(StackFixture.workingDay)
        #expect(stack.segments.map(stack.accessibilityLabel) == [
            "System prompt: ≈19.4K tokens, estimated",
            "Instruction files: ≈4.1K tokens, estimated",
            "Rules: ≈380 tokens, estimated",
            "Auto memory: ≈900 tokens, estimated",
            "Skill listing: ≈1.0K tokens, estimated",
            "Sub-agent roster: ≈790 tokens, estimated",
            "MCP tool schemas: ≈328 tokens, estimated",
            "Hook context: size not known",
            "Unattributed: ≈2.7K tokens, measured but not attributed",
        ])
        let measured = try #require(stack.measured)
        #expect(ContextStack.markerLabel(measured) == "measured first-turn median 29.6K over 12 sessions")
        #expect(ContextStack.markerLabel(.init(median: 21_000, sessions: 1)) == "measured first-turn median 21.0K over 1 session")
        #expect(ContextStack.markerCaption(measured) == "measured 29.6K · 12 sessions")
    }

    /// A component the forecaster measured rather than estimated reads "measured" and loses its "≈"; a floor says
    /// how many of its items have no size.
    @Test func aMeasuredComponentReadsMeasuredAndAFloorCountsItsUnknowns() throws {
        let stack = ContextStack(StackFixture.forecast([
            StackFixture.item(.instructions, "CLAUDE.md", 2_000, estimated: false),
            StackFixture.item(.mcpTools, "github (12 tools)", 1_200),
            StackFixture.item(.mcpTools, "grafana", 0, unknown: true),
            StackFixture.item(.mcpTools, "jira", 0, unknown: true),
        ], agent: .codex))
        let instructions = try #require(stack.segment(.category(.instructions)))
        #expect(stack.accessibilityLabel(instructions) == "Instruction files: 2.0K tokens, measured")
        #expect(stack.figure(instructions) == "2.0K")
        let mcp = try #require(stack.segment(.category(.mcpTools)))
        #expect(stack.accessibilityLabel(mcp) == "MCP tool schemas: ≈1.2K tokens, estimated; 2 more of unknown size")
    }

    /// The estimate against the median keeps the old card's wording, rounding before it picks a sign.
    @Test func theDeltaRoundsBeforeChoosingItsSign() {
        #expect(ContextStack.deltaText(estimate: 26_918, measured: 29_600) == "estimate -9% vs measured")
        #expect(ContextStack.deltaText(estimate: 1_000, measured: 1_003) == "estimate +0% vs measured")
        #expect(ContextStack.deltaText(estimate: 1_200, measured: 1_000) == "estimate +20% vs measured")
    }
}

// MARK: - Rows link to their Inventory record

extension StackFixture {
    static func skill(_ name: String, agent: AgentKind = .claude, visibleTo: Set<AgentKind> = [.claude],
                      folder: String = "/fixture/skills") -> SkillRecord {
        SkillRecord(agent: agent, scope: .user, visibleTo: visibleTo, projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: "Does \(name).", whenToUse: nil,
                    path: "\(folder)/\(name)", skillFilePath: "\(folder)/\(name)/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                    descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                    scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                    gitRemote: nil, hasHashManifest: false, contentHash: name, modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [],
                    security: SecuritySummary(), frontmatterError: nil)
    }

    static func server(_ name: String, agent: AgentKind = .claude) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio,
                        command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true,
                        enabledReason: nil, sourceFile: "/fixture/home/.claude.json", startupTimeoutSec: nil, toolTimeoutSec: nil,
                        toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0,
                        outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    static func subAgent(_ name: String, project: String) -> SubAgentRecord {
        SubAgentRecord(agent: .claude, scope: .project, projectPath: project, pluginId: nil, name: name,
                       description: "Reviews code.", path: "\(project)/.claude/agents/\(name).md", tools: [],
                       disallowedTools: [], model: nil, permissionMode: nil, maxTurns: nil, skills: [], memory: nil,
                       effort: nil, color: nil, background: nil, isolation: nil, mcpServerCount: 0, hookCount: 0,
                       mode: nil, disabled: false, bodyBytes: 0, tokensEstimate: 0, descriptionTokensEstimate: 0,
                       modified: nil, usageCount: 0, lastUsed: nil, isValid: true, skipReason: nil, extras: [:],
                       security: SecuritySummary())
    }

    static var sessionStartHook: HookRecord {
        HookRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, sourceFile: "/fixture/home/.claude/settings.json",
                   index: 0, event: "SessionStart", matcher: "", type: .command, command: "echo hi", timeoutSeconds: nil,
                   isAsync: false, scriptPath: nil, scriptExists: nil, scriptExecutable: nil, interpreter: nil,
                   estimatedStartupMs: 0, firesOnEveryTool: false, enabled: true, issues: [], security: SecuritySummary())
    }

    static func instruction(_ path: String, _ kind: InstructionKind, project: String?, unreadable: Bool = false) -> InstructionFileRecord {
        InstructionFileRecord(kind: kind, path: path, projectPath: project, loadedBy: [.claude, .codex], loadPolicy: .always, lines: 3,
                              bytes: unreadable ? 0 : 1_200, tokensEstimate: unreadable ? 0 : 300, imports: [], missingImports: [],
                              description: nil, modified: nil, warnings: [], unreadable: unreadable)
    }
}

@Suite(.sandboxedWrites)
struct ContextStackLinkTests {
    private func skill(_ name: String, agent: AgentKind = .claude, visibleTo: Set<AgentKind> = [.claude]) -> SkillRecord {
        StackFixture.skill(name, agent: agent, visibleTo: visibleTo)
    }

    private func server(_ name: String) -> MCPServerRecord { StackFixture.server(name) }

    private func bench(_ s: MCPServerRecord, tools: Int) -> MCPBenchResult {
        MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: 1, toolsListMs: 1, totalMs: 2,
                       toolCount: tools, resourceCount: 0, promptCount: 0, schemaBytes: tools * 400, schemaTokensEstimate: tools * 100,
                       serverName: nil, serverVersion: nil, protocolVersion: nil,
                       tools: (0..<tools).map { MCPToolInfo(name: "t\($0)", description: "", schemaTokensEstimate: 100, schemaBytes: 400) },
                       stderrTail: "", resolvedCommand: "/bin/echo")
    }

    private func instruction(_ path: String, _ kind: InstructionKind, project: String?, unreadable: Bool = false) -> InstructionFileRecord {
        StackFixture.instruction(path, kind, project: project, unreadable: unreadable)
    }

    private func items(_ agent: AgentKind, _ inv: Inventory, bench: [String: MCPBenchResult] = [:]) -> [ContextItem] {
        let dir = TestSandbox.tempDirectory("context-stack-links")
        var cache = ContextForecaster.FileTokenCache()
        return ContextForecaster.projectItems(
            agent: agent, project: "/fixture/p", inv: inv, bench: bench,
            claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: [:]),
            codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
            claudeWindow: 200_000, codexWindow: 272_000, cache: &cache).items
    }

    /// Each Claude Code item names the record it was charged for; what has no record names none, and what nothing
    /// sized is marked unknown rather than left at a zero that reads as measured.
    @Test func claudeItemsNameTheirRecords() throws {
        var inv = Inventory()
        let fixtureSkill = skill("release-train")
        inv.skills = [fixtureSkill]
        let command = CommandRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, kind: .claudeCommand, name: "ship",
                                    description: "Ships it.", argumentHint: nil, path: "/fixture/home/.claude/commands/ship.md",
                                    bytes: 0, tokensEstimate: 0, modified: nil, usageCount: 0)
        inv.commands = [command]
        let reviewer = StackFixture.subAgent("code-reviewer", project: "/fixture/p")
        inv.subagents = [reviewer]
        let benched = server("linear"), unbenched = server("grafana")
        inv.mcpServers = [benched, unbenched]
        inv.hooks = [StackFixture.sessionStartHook]
        let readable = instruction("/fixture/p/CLAUDE.md", .claudeMd, project: "/fixture/p")
        let unreadable = instruction("/fixture/p/CLAUDE.local.md", .claudeLocalMd, project: "/fixture/p", unreadable: true)
        inv.instructionFiles = [readable, unreadable]

        let items = items(.claude, inv, bench: [benched.id: bench(benched, tools: 4)])
        func item(_ label: String) throws -> ContextItem { try #require(items.first { $0.label == label }, "\(label) in \(items.map(\.label))") }

        #expect(try item("release-train").link == .skill(fixtureSkill.id))
        #expect(try item("ship").link == .command(command.id))
        #expect(try item(ClaudeSkillListing.bundledEntryName).link == nil)
        #expect(try item("code-reviewer").link == .subagent(reviewer.id))
        #expect(try item("Built-in agents (Explore, Plan, general-purpose, …)").link == nil)
        #expect(try item("linear (4 tools)").link == .mcpServer(benched.id))
        #expect(try item("linear tool names").link == .mcpServer(benched.id))
        #expect(try item("linear (4 tools)").tokensUnknown == false)
        let grafana = try item("grafana")
        #expect(grafana.link == .mcpServer(unbenched.id))
        #expect(grafana.tokensUnknown && grafana.tokens == 0)
        let hook = try item("1 SessionStart/UserPromptSubmit hook(s)")
        #expect(hook.link == .hooks && hook.tokensUnknown)
        #expect(try item(FS.abbreviate(readable.path)).link == .instructionFile(readable.path))
        #expect(try item(FS.abbreviate(readable.path)).tokensUnknown == false)
        // The scan could not read this one: its zero is not a size.
        let local = try item(FS.abbreviate(unreadable.path))
        #expect(local.tokensUnknown && local.link == .instructionFile(unreadable.path))
        // Every item the forecaster could tie to a record names one that is in the inventory it was given.
        for i in items { if let link = i.link { #expect(link.isListed(in: inv), "\(i.label) → \(link)") } }
        // The flag changes no number: the estimate is the sum it always was.
        #expect(items.filter { !$0.deferred }.reduce(0) { $0 + $1.tokens } == items.filter { !$0.deferred && !$0.tokensUnknown }.reduce(0) { $0 + $1.tokens })
    }

    /// Codex lists a skill by its SKILL.md path; the link still names the skill's record.
    @Test func codexSkillLinesNameTheirRecords() throws {
        var inv = Inventory()
        let s = skill("deploy", agent: .codex, visibleTo: [.codex])
        inv.skills = [s]
        let items = items(.codex, inv)
        let line = try #require(items.first { $0.category == .skills && $0.label == "deploy" })
        #expect(line.link == .skill(s.id))
    }

    /// The tab each record lives in, and whether it is still there.
    @Test func aLinkKnowsItsTabAndWhetherItsRecordIsListed() {
        #expect(InventoryLink.skill("a").tab == .skills)
        #expect(InventoryLink.command("a").tab == .rules)
        #expect(InventoryLink.instructionFile("a").tab == .rules)
        #expect(InventoryLink.mcpServer("a").tab == .mcp)
        #expect(InventoryLink.subagent("a").tab == .subagents)
        #expect(InventoryLink.hooks.tab == .hooks)
        var inv = Inventory()
        #expect(!InventoryLink.skill(skill("x").id).isListed(in: inv))
        #expect(!InventoryLink.hooks.isListed(in: inv))
        inv.skills = [skill("x")]
        #expect(InventoryLink.skill(skill("x").id).isListed(in: inv))
    }
}

// MARK: - One route to the record

@MainActor
@Suite struct ContextStackRouteTests {
    /// A row opens its record the way ⌘K opens a skill or a server: the section's request, consumed by the table that
    /// shows it, and the Inventory tab as the destination. No other route, and so no other switch.
    @Test func aRowOpensItsRecordByThePalettesRoute() {
        let model = AppModel()
        model.open(.skill("s1"))
        #expect(model.skillRequest == "s1")
        #expect(model.sectionRequest == .inventory)
        #expect(model.inventoryTabRequest == .skills)

        model.open(.mcpServer("m1"))
        #expect(model.serverRequest == "m1")
        #expect(model.inventoryTabRequest == .mcp)

        model.open(.subagent("a1"))
        #expect(model.subagentRequest == "a1")
        #expect(model.inventoryTabRequest == .subagents)

        model.open(.instructionFile("/p/CLAUDE.md"))
        #expect(model.instructionRequest == "/p/CLAUDE.md")
        #expect(model.inventoryTabRequest == .rules)

        model.open(.command("c1"))
        #expect(model.commandRequest == "c1")
        #expect(model.inventoryTabRequest == .rules)

        model.open(.hooks)
        #expect(model.sectionRequest == .inventory)
        #expect(model.inventoryTabRequest == .hooks)
        #expect(model.agentsTabRequest == nil)
    }
}

// MARK: - Drawn, in both appearances

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct ContextStackRenderTests {
    private func model(_ forecast: ContextForecast) -> (AppModel, ProjectRecord) {
        let model = AppModel()
        let project = ProjectRecord(path: StackFixture.project, name: "atlas-web", exists: true, isGitRepo: true,
                                    agents: [.claude: ProjectAgentUsage(sessions: 12), .codex: ProjectAgentUsage(sessions: 3)],
                                    localSkillCount: 0, localAgentCount: 1, localCommandCount: 0, localHookCount: 0, localMCPCount: 0,
                                    instructionFileCount: 2, hasProjectMCPJson: false, lastUsed: nil)
        model.inventory.projects = [project]
        model.forecasts[forecast.key] = forecast
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        // The records the fixture's links name, so every kind of link draws as one.
        model.inventory.instructionFiles = [StackFixture.userClaudeMd, StackFixture.projectClaudeMd, StackFixture.testingRule,
                                            StackFixture.apiRule, StackFixture.memory].map {
            StackFixture.instruction($0, .claudeMd, project: StackFixture.project)
        }
        model.inventory.skills = [StackFixture.skill("release-train", folder: StackFixture.home + "/.claude/skills")]
        model.inventory.subagents = [StackFixture.subAgent("code-reviewer", project: StackFixture.project)]
        model.inventory.mcpServers = [StackFixture.server("linear"), StackFixture.server("grafana")]
        model.inventory.hooks = [StackFixture.sessionStartHook]
        let links = forecast.items.compactMap(\.link)
        #expect(links.allSatisfy { $0.isListed(in: model.inventory) }, "a fixture link names no record: \(links)")
        return (model, project)
    }

    /// The project page at the sizes the layout suite opens it at (820 × 640, 1180 × 860), and tall enough to see the
    /// rows, in light and dark: measured above the stack, with no sessions, and with the median inside the stack.
    @Test func theProjectPageLeadsWithTheStack() throws {
        var noSessions = StackFixture.workingDay
        noSessions.measuredFirstTurn = []
        var overcount = StackFixture.workingDay
        overcount.measuredFirstTurn = [24_000, 24_400, 25_100]
        for (name, forecast) in [("measured", StackFixture.workingDay), ("no-sessions", noSessions), ("overcount", overcount)] {
            let (model, project) = model(forecast)
            for scheme in [ColorScheme.light, .dark] {
                for size in [NSSize(width: 820, height: 640), NSSize(width: 1180, height: 860), NSSize(width: 1180, height: 1500)] {
                    try renderForReview(ProjectDetail(project: project).environmentObject(model).groupBoxStyle(HerdwayCardStyle())
                                            .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                        size: size, name: "context-stack-\(name)-\(scheme)-\(Int(size.width))x\(Int(size.height))")
                }
            }
        }
    }

    /// Up to fourteen rows the table shows them all. It was sized at 24 pt a row and a 30 pt header, which AppKit
    /// lays out at 33 with the inset style's padding, so the last row of a short list lost 3 pt.
    @Test func aShortListShowsEveryRow() async throws {
        let (model, _) = model(StackFixture.workingDay)
        let card = ContextStackCard(forecast: StackFixture.workingDay, agents: [.claude, .codex], agent: .constant(.claude),
                                    filter: .instructions, hovered: nil)
        let m = try await TableFit.measure(GroupBox { card }.groupBoxStyle(HerdwayCardStyle()).padding(20).environmentObject(model),
                                     size: NSSize(width: 900, height: 1_000), pick: TableFit.firstColumn("Category"))
        #expect(m.rows == 3)
        #expect(m.hidden < 0.5, "\(m.hidden) pt of the last row hidden; AppKit's rows are \(m.row) pt")
    }

    /// The card with a filter on and a segment under the pointer: one category's rows, the others' segments and
    /// chips stepped back, and the removable chip above the rows.
    @Test func aFilteredAndAHoveredCard() throws {
        let (model, _) = model(StackFixture.workingDay)
        let states: [(name: String, filter: ContextCategory?, hovered: ContextStack.Part?)] = [
            ("filtered", .rules, nil), ("hovered", nil, .category(.instructions)),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, filter, hovered) in states {
                let card = ContextStackCard(forecast: StackFixture.workingDay, agents: [.claude, .codex], agent: .constant(.claude),
                                            filter: filter, hovered: hovered)
                try renderForReview(GroupBox { card }.groupBoxStyle(HerdwayCardStyle()).padding(20).environmentObject(model)
                                        .frame(maxHeight: .infinity, alignment: .top)
                                        .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 900, height: 820), name: "context-stack-card-\(name)-\(scheme)")
            }
        }
    }

    /// The bar as the keyboard leaves it, two steps along — the ring around the segment, the rest stepped back —
    /// and the ⓘ's panel, with and without a measurement.
    @Test func theKeyboardRingAndTheInfoPanel() throws {
        let stack = ContextStack(StackFixture.workingDay)
        var noSessions = StackFixture.workingDay
        noSessions.measuredFirstTurn = []
        let parts = stack.drawn.map(\.part)
        let focused = ContextStack.moved(from: ContextStack.moved(from: nil, by: 1, in: parts), by: 1, in: parts)
        #expect(focused == .category(.instructions))
        for scheme in [ColorScheme.light, .dark] {
            let bar = ContextStackBar(stack: stack, lead: ContextStack.lead(hovered: nil, focused: focused, filter: nil), filter: nil,
                                      focusedPart: focused, hovered: .constant(nil), activate: { _ in })
            try renderForReview(bar.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(HerdwayTheme.canvas)
                                    .preferredColorScheme(scheme),
                                size: NSSize(width: 760, height: 110), name: "context-stack-bar-focused-\(scheme)")
            for (name, forecast) in [("measured", StackFixture.workingDay), ("no-sessions", noSessions)] {
                try renderForReview(ContextStackInfoPanel(forecast: forecast, stack: ContextStack(forecast))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                        .background(HerdwayTheme.surface).preferredColorScheme(scheme),
                                    size: NSSize(width: 400, height: 250), name: "context-stack-info-\(name)-\(scheme)")
            }
        }
    }
}
