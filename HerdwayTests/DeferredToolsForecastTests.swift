import Testing
import SwiftUI
import AppKit
@testable import Herdway

// RECORD_PLAN T94 · Deferred tools in the context stack. Claude Code 2.1.294 announces a deferred MCP tool by its
// name alone and sends a tool's definition only when tool search is off for it; the forecast charged every Claude Code
// server as deferred whatever the settings said, and priced the names at twelve tokens a tool plus forty. These
// fixtures pin the setting as the binary reads it (`ClaudeToolSearch`), the record before the setting
// (`ContextForecaster.claudeMCPPlan`), what each server is charged with, the floor the stack never goes below, the line
// and the ⓘ the stack prints, and the words those use.

private enum Deferred {
    static let project = "/fixture/deferred/atlas"

    static func home(_ purpose: String) -> URL { TestSandbox.tempDirectory("deferred-\(purpose)") }

    static func server(_ name: String, scope: ConfigScope = .user, project: String? = nil, plugin: String? = nil,
                       source: String = "/fixture/deferred/home/.claude.json") -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: scope, projectPath: project, pluginId: plugin, name: name, transport: .stdio,
                        command: "/bin/echo", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                        enabled: true, enabledReason: nil, sourceFile: source, startupTimeoutSec: nil,
                        toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/bin/echo",
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// `tools` tools of `perTool` schema tokens each, named `t0`, `t1`…
    static func bench(_ s: MCPServerRecord, tools: Int, perTool: Int = 100) -> MCPBenchResult {
        let names = (0..<tools).map { "t\($0)" }
        return MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: 50, toolsListMs: 5, totalMs: 55,
                              toolCount: names.count, resourceCount: 0, promptCount: 0, schemaBytes: names.count * perTool * 4,
                              schemaTokensEstimate: names.count * perTool, serverName: nil, serverVersion: nil, protocolVersion: nil,
                              tools: names.map { MCPToolInfo(name: $0, description: "", schemaTokensEstimate: perTool, schemaBytes: perTool * 4) },
                              stderrTail: "", resolvedCommand: "/bin/echo")
    }

    /// A Claude Code configuration whose user settings carry `env`, with `state` as its `~/.claude.json`.
    static func claude(_ home: URL, env: [String: Any] = [:], localEnv: [String: Any] = [:], state: [String: Any] = [:]) -> ClaudeConfig {
        var settings: [String: Any] = ["disableBundledSkills": true]
        if !env.isEmpty { settings["env"] = env }
        return ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: settings,
                            state: state, localSettings: localEnv.isEmpty ? [:] : ["env": localEnv])
    }

    static func items(_ servers: [MCPServerRecord], bench: [String: MCPBenchResult], claude: ClaudeConfig, login: [String: String] = [:],
                      records: [DeferredToolNames?] = [], window: Int = 200_000, project: String = project) -> ContextForecaster.ProjectItems {
        var inv = Inventory()
        inv.mcpServers = servers
        var cache = ContextForecaster.FileTokenCache()
        return ContextForecaster.projectItems(agent: .claude, project: project, inv: inv, bench: bench, claude: claude,
                                              codex: CodexConfig(home: claude.home, configPath: claude.home.appending(path: "config.toml").path, text: ""),
                                              claudeWindow: window, loginEnvironment: login, deferredToolRecords: records, cache: &cache)
    }

    /// The three-tool server most fixtures use, benched at 100 tokens a tool.
    static let linear = server("linear")
    static var linearBench: [String: MCPBenchResult] { [linear.id: bench(linear, tools: 3)] }
    static let linearNames = ["mcp__linear__t0", "mcp__linear__t1", "mcp__linear__t2"]
}

// MARK: - The setting, as Claude Code 2.1.294 reads it

@Suite struct ClaudeToolSearchSettingTests {
    private func mode(_ env: [String: String]) -> ClaudeToolSearch.Mode { ClaudeToolSearch.resolve(env).mode }

    /// Unset is on, and so is any value the binary does not recognise (`PMe` ends in "tst").
    @Test func unsetAndUnknownValuesAreOn() {
        #expect(ClaudeToolSearch.resolve([:]) == ClaudeToolSearch())
        #expect(ClaudeToolSearch.resolve([:]).cause == .unset)
        #expect(mode(["ENABLE_TOOL_SEARCH": "maybe"]) == .on)
        #expect(mode(["ENABLE_TOOL_SEARCH": ""]) == .on)
    }

    /// `Le` and `ps`: any case, trimmed.
    @Test func trueAndFalseInEverySpellingTheBinaryAccepts() {
        for v in ["true", "1", "YES", " on "] {
            #expect(mode(["ENABLE_TOOL_SEARCH": v]) == .on, "\(v)")
            #expect(ClaudeToolSearch.resolve(["ENABLE_TOOL_SEARCH": v]).cause == .enableToolSearch)
        }
        for v in ["false", "0", "No", "OFF "] { #expect(mode(["ENABLE_TOOL_SEARCH": v]) == .off, "\(v)") }
    }

    /// `auto` is 10 %; `auto:N` is N %, 0 always and 100 or more never, and a value that is no number 10 % (`Kno`,
    /// `PWe`). The number is read the way JavaScript's `parseInt` reads it (`ud`).
    @Test func autoAndAutoN() {
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto"]) == .auto(percent: 10))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:5"]) == .auto(percent: 5))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:0"]) == .on)
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:-3"]) == .on)
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:100"]) == .off)
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:150"]) == .off)
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:abc"]) == .auto(percent: 10))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:"]) == .auto(percent: 10))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:15.5"]) == .auto(percent: 15))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto: 20"]) == .auto(percent: 20))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:2e1"]) == .auto(percent: 20))
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:1.5e0"]) == .auto(percent: 10), "an exponent that is no whole number is NaN")
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto:1,000"]) == .off)
        // Exact, as the binary compares them: neither is auto.
        #expect(mode(["ENABLE_TOOL_SEARCH": "AUTO"]) == .on)
        #expect(mode(["ENABLE_TOOL_SEARCH": "auto :5"]) == .on)
    }

    @Test func javaScriptIntegersAsUdReadsThem() {
        #expect(ClaudeToolSearch.jsInteger("12") == 12)
        #expect(ClaudeToolSearch.jsInteger("+7x") == 7)
        #expect(ClaudeToolSearch.jsInteger("-4") == -4)
        #expect(ClaudeToolSearch.jsInteger("5%") == 5)
        #expect(ClaudeToolSearch.jsInteger("1e2") == 100)
        #expect(ClaudeToolSearch.jsInteger("1_000") == 1_000)
        #expect(ClaudeToolSearch.jsInteger("") == nil)
        #expect(ClaudeToolSearch.jsInteger("-") == nil)
        #expect(ClaudeToolSearch.jsInteger(".5") == nil)
        #expect(ClaudeToolSearch.jsInteger("99999999999999999999") == Int(1e15))
    }

    /// A boolean variable: `1`, `true`, `yes`, `on` turn tool search off; `0` does not.
    @Test func disablingExperimentalBetasTurnsItOff() {
        let off = ClaudeToolSearch.resolve(["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1", "ENABLE_TOOL_SEARCH": "true"])
        #expect(off.mode == .off)
        #expect(off.cause == .disableExperimentalBetas)
        #expect(mode(["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "0"]) == .on)
        // `force` wins over it on the first-party API, and not on another provider.
        #expect(mode(["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "true", "ENABLE_TOOL_SEARCH": "force"]) == .on)
        #expect(mode(["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "true", "ENABLE_TOOL_SEARCH": "force", "CLAUDE_CODE_USE_BEDROCK": "1"]) == .off)
    }

    /// Unset, on the first-party API, through a base URL that is not `api.anthropic.com`: off (`Oh`, `pi`). Set, or on
    /// another provider, the base URL decides nothing.
    @Test func aThirdPartyBaseURLTurnsAnUnsetSearchOff() {
        let proxy = ClaudeToolSearch.resolve(["ANTHROPIC_BASE_URL": "https://llm-proxy.example.com/v1"])
        #expect(proxy.mode == .off)
        #expect(proxy.cause == .thirdPartyBaseURL)
        #expect(mode(["ANTHROPIC_BASE_URL": "https://api.anthropic.com"]) == .on)
        #expect(mode(["ANTHROPIC_BASE_URL": "https://API.anthropic.com:443/"]) == .on)
        #expect(mode(["ANTHROPIC_BASE_URL": "https://api.anthropic.com:8443"]) == .off)
        #expect(mode(["ANTHROPIC_BASE_URL": "not a url"]) == .off)
        #expect(mode(["ANTHROPIC_BASE_URL": ""]) == .on)
        #expect(mode(["ANTHROPIC_BASE_URL": "https://llm-proxy.example.com", "ENABLE_TOOL_SEARCH": "true"]) == .on)
        #expect(mode(["ANTHROPIC_BASE_URL": "https://llm-proxy.example.com", "CLAUDE_CODE_USE_VERTEX": "1"]) == .on)
        // A value of spaces is unset where the base URL is checked.
        #expect(mode(["ANTHROPIC_BASE_URL": "https://llm-proxy.example.com", "ENABLE_TOOL_SEARCH": "  "]) == .off)
    }

    /// `qVt`: floor(window × percent / 100).
    @Test func theAutoThresholdIsAShareOfTheWindow() {
        #expect(ClaudeToolSearch.autoThreshold(window: 200_000, percent: 10) == 20_000)
        #expect(ClaudeToolSearch.autoThreshold(window: 1_000_000, percent: 10) == 100_000)
        #expect(ClaudeToolSearch.autoThreshold(window: 199_999, percent: 10) == 19_999)
        #expect(ClaudeToolSearch.autoThreshold(window: 200_000, percent: 7) == 14_000)
        #expect(ClaudeToolSearch.autoThreshold(window: -5, percent: 10) == 0)
    }

    /// Settings files over the login environment, the project's over the user's, `.local` over its neighbour — each
    /// named where it was set.
    @Test func theSessionEnvironmentNamesWhereEachValueWasSet() throws {
        let home = Deferred.home("env")
        let project = home.appending(path: "p")
        try FileManager.default.createDirectory(at: project.appending(path: ".claude"), withIntermediateDirectories: true)
        try #"{"env": {"ENABLE_TOOL_SEARCH": "false", "FLAG": true, "N": 3}}"#
            .write(to: project.appending(path: ".claude/settings.json"), atomically: true, encoding: .utf8)
        let claude = Deferred.claude(home, env: ["ENABLE_TOOL_SEARCH": "true", "ANTHROPIC_BASE_URL": "https://x.example"],
                                     localEnv: ["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "0"])
        let env = ContextForecaster.claudeSessionEnvironment(project: project.path, claude: claude,
                                                             login: ["ENABLE_TOOL_SEARCH": "auto", "PATH": "/bin", "ANTHROPIC_BASE_URL": "https://y.example"])
        #expect(env.values["ENABLE_TOOL_SEARCH"] == "false")
        #expect(env.origins["ENABLE_TOOL_SEARCH"] == ".claude/settings.json's env")
        #expect(env.values["ANTHROPIC_BASE_URL"] == "https://x.example")
        #expect(env.origins["ANTHROPIC_BASE_URL"] == "settings.json's env")
        #expect(env.origins["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"] == "settings.local.json's env")
        #expect(env.origins["PATH"] == "your login environment")
        #expect(env.values["FLAG"] == "true" && env.values["N"] == "3")
    }
}

// MARK: - What each server is charged with

@Suite(.sandboxedWrites)
struct DeferredToolsForecastTests {
    private func mcp(_ r: ContextForecaster.ProjectItems) -> [ContextItem] { r.items.filter { $0.category == .mcpTools } }

    /// Unset, with no session on record: deferred, estimated. The schemas wait behind tool search, out of the bar;
    /// the names are in it, priced as the lines Claude Code writes rather than at twelve tokens a tool plus forty.
    @Test func unsetDefersEveryServerAsAnEstimate() throws {
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("unset")))
        let items = mcp(r)
        #expect(items.map(\.label) == ["linear (3 tools)", "linear tool names"])
        let schemas = try #require(items.first)
        #expect(schemas.deferred && schemas.tokens == 300)
        #expect(schemas.toolLoading == MCPToolLoading(mode: .deferred, measured: false))
        let names = try #require(items.last)
        #expect(!names.deferred)
        #expect(names.tokens == ContextForecaster.announcementTokens(Deferred.linearNames))
        #expect(names.tokens != 12 * 3 + 40, "the old flat price")
        #expect(names.note == "Names stay in context for tool search (estimated)")
        let split = try #require(r.mcpSplit)
        #expect(split.sentTools == 0 && split.deferredTools == 3 && split.estimatedServers == 1 && !split.isMeasured)
        #expect(DeferredToolsCopy.source(split) == "Estimated from ENABLE_TOOL_SEARCH (not set: on).")
    }

    /// `true` changes nothing but the sentence, which names where it was set.
    @Test func trueDefersAndSaysWhereItWasSet() throws {
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench,
                               claude: Deferred.claude(Deferred.home("true"), env: ["ENABLE_TOOL_SEARCH": "true"]))
        #expect(mcp(r).map(\.deferred) == [true, false])
        #expect(DeferredToolsCopy.source(try #require(r.mcpSplit)) == "Estimated from ENABLE_TOOL_SEARCH (true in settings.json's env: on).")
    }

    /// `false`: the schemas are in every request, so they are in the bar, and no names line is charged.
    @Test func falseSendsEveryServerInFull() throws {
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench,
                               claude: Deferred.claude(Deferred.home("false"), env: ["ENABLE_TOOL_SEARCH": "false"]))
        let items = mcp(r)
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(!item.deferred && item.tokens == 300)
        #expect(item.note == "Sent in full: tool search is off (estimated)")
        #expect(item.toolLoading == MCPToolLoading(mode: .sent, measured: false))
        let split = try #require(r.mcpSplit)
        #expect(split.sentTools == 3 && split.deferredTools == 0)
        #expect(DeferredToolsCopy.line(split) == "MCP tools · 3 sent, 0 deferred")
        #expect(DeferredToolsCopy.source(split) == "Estimated from ENABLE_TOOL_SEARCH (false in settings.json's env: off).")
        // From the login environment when no settings file sets it, and the settings file's value when both do.
        let login = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("login")),
                                   login: ["ENABLE_TOOL_SEARCH": "0"])
        #expect(DeferredToolsCopy.source(try #require(login.mcpSplit)) == "Estimated from ENABLE_TOOL_SEARCH (0 in your login environment: off).")
        let both = Deferred.items([Deferred.linear], bench: Deferred.linearBench,
                                  claude: Deferred.claude(Deferred.home("both"), env: ["ENABLE_TOOL_SEARCH": "true"]),
                                  login: ["ENABLE_TOOL_SEARCH": "false"])
        #expect(both.mcpSplit?.deferredTools == 3)
    }

    /// `auto`: deferred once the schemas reach 10 % of the window — 20,000 tokens of 200K — and sent below it, on
    /// either side of the line, and at a 1M window the same schemas are sent.
    @Test func autoOnBothSidesOfItsThreshold() throws {
        let claude = Deferred.claude(Deferred.home("auto"), env: ["ENABLE_TOOL_SEARCH": "auto"])
        func split(tools: Int, window: Int = 200_000) throws -> MCPToolSplit {
            let s = Deferred.server("big")
            return try #require(Deferred.items([s], bench: [s.id: Deferred.bench(s, tools: tools, perTool: 1_000)], claude: claude, window: window).mcpSplit)
        }
        let under = try split(tools: 19)
        #expect(under.sentTools == 19 && under.deferredTools == 0)
        #expect(under.autoTokens == 19_000 && under.autoThreshold == 20_000)
        #expect(DeferredToolsCopy.source(under)
                == "Estimated from ENABLE_TOOL_SEARCH (auto in settings.json's env: off, as these schemas stay under 10% of the context window).")
        let at = try split(tools: 20)
        #expect(at.deferredTools == 20, "reaching the threshold is enough (`h >= M`)")
        let over = try split(tools: 30)
        #expect(over.deferredTools == 30)
        #expect(DeferredToolsCopy.source(over)
                == "Estimated from ENABLE_TOOL_SEARCH (auto in settings.json's env: on, as these schemas reach 10% of the context window).")
        #expect(try split(tools: 30, window: 1_000_000).sentTools == 30)

        let small = Deferred.server("small")
        let r = Deferred.items([small], bench: [small.id: Deferred.bench(small, tools: 2, perTool: 1_000)], claude: claude)
        #expect(mcp(r).first?.note == "Sent in full: under auto's 10% of the context window (estimated)")
    }

    /// `auto:N` moves the line: 5 % of 200K is 10,000.
    @Test func autoNOnBothSidesOfItsThreshold() throws {
        let claude = Deferred.claude(Deferred.home("autoN"), env: ["ENABLE_TOOL_SEARCH": "auto:5"])
        let a = Deferred.server("a")
        let under = try #require(Deferred.items([a], bench: [a.id: Deferred.bench(a, tools: 9, perTool: 1_000)], claude: claude).mcpSplit)
        #expect(under.sentTools == 9 && under.autoThreshold == 10_000)
        let over = try #require(Deferred.items([a], bench: [a.id: Deferred.bench(a, tools: 12, perTool: 1_000)], claude: claude).mcpSplit)
        #expect(over.deferredTools == 12)
        // The schemas of every server are weighed together: two of 6,000 each are over the line where one is not.
        let b = Deferred.server("b")
        let pair = try #require(Deferred.items([a, b], bench: [a.id: Deferred.bench(a, tools: 6, perTool: 1_000), b.id: Deferred.bench(b, tools: 6, perTool: 1_000)],
                                               claude: claude).mcpSplit)
        #expect(pair.deferredTools == 12 && pair.sentTools == 0)
        // Nothing sized: no schema to weigh, and the sentence says so rather than calling it under.
        let unsized = try #require(Deferred.items([a], bench: [:], claude: claude).mcpSplit)
        #expect(unsized.autoTokens == nil && unsized.unsizedServers == 1)
        #expect(DeferredToolsCopy.source(unsized).contains("no schema here is sized yet against 5% of the context window"))
        // 0 is always and 100 never, whatever the schemas.
        let always = Deferred.claude(Deferred.home("auto0"), env: ["ENABLE_TOOL_SEARCH": "auto:0"])
        #expect(Deferred.items([a], bench: [a.id: Deferred.bench(a, tools: 1)], claude: always).mcpSplit?.deferredTools == 1)
        let never = Deferred.claude(Deferred.home("auto100"), env: ["ENABLE_TOOL_SEARCH": "auto:100"])
        #expect(Deferred.items([a], bench: [a.id: Deferred.bench(a, tools: 300, perTool: 1_000)], claude: never).mcpSplit?.sentTools == 300)
    }

    @Test func disablingExperimentalBetasSendsEveryServerInFull() throws {
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench,
                               claude: Deferred.claude(Deferred.home("betas"), env: ["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1"]))
        let split = try #require(r.mcpSplit)
        #expect(split.sentTools == 3)
        #expect(DeferredToolsCopy.source(split) == "Estimated from CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS (1 in settings.json's env: off).")
        let proxy = Deferred.items([Deferred.linear], bench: Deferred.linearBench,
                                   claude: Deferred.claude(Deferred.home("proxy"), env: ["ANTHROPIC_BASE_URL": "https://llm-proxy.example.com"]))
        #expect(proxy.mcpSplit?.sentTools == 3)
        #expect(DeferredToolsCopy.source(try #require(proxy.mcpSplit)).hasPrefix("Estimated from ANTHROPIC_BASE_URL (a host other than api.anthropic.com"))
    }

    /// A session's record decides before the setting does. The names it announced are the names charged — two here,
    /// where the bench lists three — and a name no configured server owns (a claude.ai connector's) is left to the
    /// calibrated baseline it is already part of.
    @Test func aProjectWithSessionRecordsIsMeasured() throws {
        let record = DeferredToolNames(sent: [], deferred: ["WebFetch", "mcp__linear__create_issue", "mcp__linear__list_issues", "mcp__claude_ai_Gmail__search"])
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("measured")), records: [record])
        let items = mcp(r)
        #expect(items.map(\.label) == ["linear (3 tools)", "linear tool names"])
        #expect(items.allSatisfy { $0.toolLoading == MCPToolLoading(mode: .deferred, measured: true) })
        #expect(items.last?.tokens == ContextForecaster.announcementTokens(["mcp__linear__create_issue", "mcp__linear__list_issues"]))
        #expect(items.last?.note == "Names stay in context for tool search (measured)")
        let split = try #require(r.mcpSplit)
        #expect(split.isMeasured && split.deferredTools == 2 && split.announcedNames == 2 && split.sessions == 1)
        #expect(DeferredToolsCopy.provenance(split) == "measured")
        #expect(DeferredToolsCopy.source(split) == "From your last session in this project, which announced 2 tool names without their schemas.")
    }

    /// The newest session recorded nothing (or did not name the server); the one before it did.
    @Test func aMeasurementFromAnOlderSessionSaysHowFarBack() throws {
        let named = DeferredToolNames(deferred: Deferred.linearNames)
        let other = DeferredToolNames(deferred: ["WebFetch"])
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("older")),
                               records: [nil, other, named, DeferredToolNames(deferred: ["mcp__linear__gone"])])
        let split = try #require(r.mcpSplit)
        #expect(split.isMeasured && split.sessions == 3 && split.deferredTools == 3)
        #expect(DeferredToolsCopy.source(split) == "From your last 3 sessions in this project, which announced 3 tool names without their schemas.")
    }

    /// The record wins over a setting that has changed since, and the ⓘ says the next session settles it.
    @Test func aRecordThatDisagreesWithTheSettingsSaysSo() throws {
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench,
                               claude: Deferred.claude(Deferred.home("differs"), env: ["ENABLE_TOOL_SEARCH": "false"]),
                               records: [DeferredToolNames(deferred: Deferred.linearNames)])
        let split = try #require(r.mcpSplit)
        #expect(split.deferredTools == 3 && split.isMeasured && split.settingDiffers)
        #expect(DeferredToolsCopy.source(split).hasSuffix("Your settings now give a different split; your next session in this project measures it."))
    }

    /// Tool search off writes no record, so a session without one that is newer than the last record is the setting
    /// at work: the old record stops deciding, and the ⓘ no longer promises a measurement that already happened.
    @Test func aRecordOlderThanASessionRunWithToolSearchOffNoLongerDecides() throws {
        let off = Deferred.claude(Deferred.home("off-since"), env: ["ENABLE_TOOL_SEARCH": "false"])
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: off,
                               records: [nil, nil, DeferredToolNames(deferred: Deferred.linearNames)])
        let split = try #require(r.mcpSplit)
        #expect(!split.isMeasured && !split.settingDiffers && split.deferredTools == 0 && split.sentTools == 3)
        #expect(mcp(r).first { $0.label == "linear (3 tools)" }?.toolLoading == MCPToolLoading(mode: .sent, measured: false))
        #expect(!DeferredToolsCopy.source(split).contains("next session"))
        // With tool search on, a session with no record says nothing, and the older record still decides.
        let on = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("on-since")),
                                records: [nil, nil, DeferredToolNames(deferred: Deferred.linearNames)])
        #expect(on.mcpSplit?.isMeasured == true && on.mcpSplit?.deferredTools == 3)
    }

    /// Absent from a record is not "sent in full": a server can miss the first request while it connects, or be newer
    /// than the session. It is estimated, and one estimated server makes the whole split an estimate.
    @Test func aServerTheRecordDoesNotNameIsEstimatedNotSent() throws {
        let github = Deferred.server("github")
        let r = Deferred.items([Deferred.linear, github], bench: Deferred.linearBench.merging([github.id: Deferred.bench(github, tools: 4)]) { a, _ in a },
                               claude: Deferred.claude(Deferred.home("absent")), records: [DeferredToolNames(deferred: Deferred.linearNames)])
        let byLabel = Dictionary(mcp(r).map { ($0.label, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(byLabel["github (4 tools)"]?.toolLoading == MCPToolLoading(mode: .deferred, measured: false))
        #expect(byLabel["github (4 tools)"]?.deferred == true)
        #expect(byLabel["linear (3 tools)"]?.toolLoading == MCPToolLoading(mode: .deferred, measured: true))
        let split = try #require(r.mcpSplit)
        #expect(!split.isMeasured && split.measuredServers == 1 && split.estimatedServers == 1 && split.deferredTools == 7)
        #expect(DeferredToolsCopy.source(split) == "From your last session in this project, which announced 3 tool names without their schemas. "
                + "Estimated for the other server from ENABLE_TOOL_SEARCH (not set: on).")
    }

    /// A record that lists a tool without `defer_loading` is the one measured "sent in full".
    @Test func aToolTheRecordListsAsSentIsMeasuredSent() throws {
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("sent")),
                               records: [DeferredToolNames(sent: Deferred.linearNames, deferred: ["WebFetch"])])
        let item = try #require(mcp(r).first)
        #expect(!item.deferred && item.note == "Sent in full (measured)")
        let split = try #require(r.mcpSplit)
        #expect(split.isMeasured && split.sentTools == 3 && split.recordedSent == 3)
        #expect(DeferredToolsCopy.source(split) == "From your last session in this project, which sent 3 tools in full.")
    }

    /// `alwaysLoad: true` where Herdway reads the server from — `~/.claude.json` at user and local scope, a `.mcp.json`
    /// — sends it in full under any setting; a string "true" is not the boolean Claude Code's schema takes.
    @Test func anAlwaysLoadServerIsSentInFull() throws {
        let home = Deferred.home("always")
        let state = home.appending(path: ".claude.json").path
        let github = Deferred.server("github", source: state)
        let db = Deferred.server("db", scope: .project, project: Deferred.project, source: state)
        let quoted = Deferred.server("quoted", source: state)
        let dir = home.appending(path: "repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"mcpServers": {"docs": {"command": "x", "alwaysLoad": true}}}"#.write(to: dir.appending(path: ".mcp.json"), atomically: true, encoding: .utf8)
        let docs = Deferred.server("docs", scope: .project, project: Deferred.project, source: dir.appending(path: ".mcp.json").path)
        let claude = Deferred.claude(home, state: [
            "mcpServers": ["github": ["command": "x", "alwaysLoad": true], "quoted": ["command": "x", "alwaysLoad": "true"]],
            "projects": [Deferred.project: ["mcpServers": ["db": ["command": "x", "alwaysLoad": true]]]],
        ])
        var cache = ContextForecaster.FileTokenCache()
        #expect(ContextForecaster.claudeAlwaysLoad(github, claude: claude, cache: &cache))
        #expect(ContextForecaster.claudeAlwaysLoad(db, claude: claude, cache: &cache))
        #expect(ContextForecaster.claudeAlwaysLoad(docs, claude: claude, cache: &cache))
        #expect(!ContextForecaster.claudeAlwaysLoad(quoted, claude: claude, cache: &cache))
        #expect(!ContextForecaster.claudeAlwaysLoad(Deferred.linear, claude: claude, cache: &cache))

        let bench = Deferred.linearBench.merging([github.id: Deferred.bench(github, tools: 5)]) { a, _ in a }
        let r = Deferred.items([Deferred.linear, github], bench: bench, claude: claude)
        let item = try #require(mcp(r).first { $0.label == "github (5 tools)" })
        #expect(!item.deferred && item.note == "Sent in full: alwaysLoad is set for this server (estimated)")
        let split = try #require(r.mcpSplit)
        #expect(split.sentTools == 5 && split.deferredTools == 3 && split.alwaysLoad == ["github"])
        #expect(DeferredToolsCopy.line(split) == "MCP tools · 5 sent, 3 deferred")
        #expect(DeferredToolsCopy.source(split) == "Estimated from ENABLE_TOOL_SEARCH (not set: on) and alwaysLoad on github.")
        // Alone, the setting plays no part in the sentence.
        let alone = try #require(Deferred.items([github], bench: bench, claude: claude).mcpSplit)
        #expect(DeferredToolsCopy.source(alone) == "Estimated from alwaysLoad on github.")
        // And `auto` does not weigh an alwaysLoad server's schemas toward its threshold.
        let auto = Deferred.claude(home, env: ["ENABLE_TOOL_SEARCH": "auto:1"], state: claude.state)
        let big = [github.id: Deferred.bench(github, tools: 30, perTool: 1_000), Deferred.linear.id: Deferred.bench(Deferred.linear, tools: 3)]
        let weighed = try #require(Deferred.items([Deferred.linear, github], bench: big, claude: auto).mcpSplit)
        #expect(weighed.autoTokens == 300 && weighed.sentTools == 33)
    }

    /// `mcp__a__b__x` is the tool of a server called `a__b`, not of one called `a`; a plugin's server is
    /// `plugin_<plugin>_<server>` and never takes a user server's names.
    @Test func namesGoToTheServerWithTheLongestPrefix() throws {
        let a = Deferred.server("a"), ab = Deferred.server("a__b")
        let plugin = Deferred.server("github", scope: .plugin, plugin: "gh@market", source: "/fixture/plugins/gh/.mcp.json")
        let user = Deferred.server("github")
        #expect(ContextForecaster.claudeToolServerPart(plugin) == "plugin_gh_github")
        let record = DeferredToolNames(deferred: ["mcp__a__x", "mcp__a__b__y", "mcp__a__b__z", "mcp__plugin_gh_github__create", "mcp__github__list"])
        let plan = ContextForecaster.claudeMCPPlan([a, ab, plugin, user], bench: [:], alwaysLoad: [], records: [record],
                                                   setting: ClaudeToolSearch(), window: 200_000)
        #expect(plan.decisions.map(\.names) == [["mcp__a__x"], ["mcp__a__b__y", "mcp__a__b__z"], ["mcp__plugin_gh_github__create"], ["mcp__github__list"]])
        #expect(plan.split.deferredTools == 5 && plan.split.isMeasured)
    }

    /// The record names what nothing benched: the names are charged, the schemas stay unknown — never zero.
    @Test func anUnbenchedServerIsChargedItsRecordedNames() throws {
        let grafana = Deferred.server("grafana")
        let names = ["mcp__grafana__query", "mcp__grafana__dashboards"]
        let r = Deferred.items([grafana], bench: [:], claude: Deferred.claude(Deferred.home("unbenched")), records: [DeferredToolNames(deferred: names)])
        let items = mcp(r)
        #expect(items.map(\.label) == ["grafana", "grafana tool names"])
        #expect(items[0].tokensUnknown && items[0].deferred && items[0].tokens == 0)
        #expect(!items[1].tokensUnknown && items[1].tokens == ContextForecaster.announcementTokens(names))
        #expect(r.mcpSplit?.deferredTools == 2 && r.mcpSplit?.unsizedServers == 0)
        // Without a record nothing counted its tools: one row of unknown size, and the line says so — without two zeros
        // that would read as counted.
        let unknown = Deferred.items([grafana], bench: [:], claude: Deferred.claude(Deferred.home("unknown")))
        #expect(mcp(unknown).count == 1)
        let split = try #require(unknown.mcpSplit)
        #expect(DeferredToolsCopy.line(split) == "MCP tools · 1 server not measured")
        #expect(DeferredToolsCopy.accessibilityLabel(split) == "MCP tools: 1 server not measured, estimated")
        // Beside a counted server, the counts stand and the unmeasured one is added.
        let mixed = try #require(Deferred.items([Deferred.linear, grafana], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("mixed"))).mcpSplit)
        #expect(DeferredToolsCopy.line(mixed) == "MCP tools · 0 sent, 3 deferred · 1 server not measured")
        // Sent in full and unbenched: in the bar, of unknown size, saying both.
        let sent = Deferred.items([grafana], bench: [:], claude: Deferred.claude(Deferred.home("unknown-sent"), env: ["ENABLE_TOOL_SEARCH": "off"]))
        let row = try #require(mcp(sent).first)
        #expect(!row.deferred && row.tokensUnknown)
        #expect(row.note == "Not measured yet: run MCP Bench · Sent in full: tool search is off (estimated)")
    }

    /// The index keeps 200 names of each kind; a record at that limit can hold part of a server's list, and the
    /// bench's whole list is charged instead.
    @Test func aRecordAtItsLimitDefersToTheBenchsList() throws {
        let filler = (0..<(DeferredToolNames.limit - 1)).map { "Builtin\($0)" }
        let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("cap")),
                               records: [DeferredToolNames(deferred: filler + ["mcp__linear__t0"])])
        let split = try #require(r.mcpSplit)
        #expect(split.isMeasured && split.announcedNames == 1 && split.deferredTools == 3)
        #expect(mcp(r).last?.tokens == ContextForecaster.announcementTokens(Deferred.linearNames))
    }

    /// Only Claude Code's servers are split; every other agent keeps its own branch.
    @Test func otherAgentsAreNotSplit() {
        let dir = Deferred.home("codex")
        var inv = Inventory()
        let codex = MCPServerRecord(agent: .codex, scope: .user, projectPath: nil, pluginId: nil, name: "srv", transport: .stdio,
                                    command: "/bin/echo", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                                    enabled: true, enabledReason: nil, sourceFile: "/fixture/config.toml", startupTimeoutSec: nil,
                                    toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/bin/echo",
                                    commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
        inv.mcpServers = [codex]
        var cache = ContextForecaster.FileTokenCache()
        let r = ContextForecaster.projectItems(agent: .codex, project: Deferred.project, inv: inv, bench: [codex.id: Deferred.bench(codex, tools: 3)],
                                               claude: Deferred.claude(dir), codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
                                               claudeWindow: 200_000, loginEnvironment: ["ENABLE_TOOL_SEARCH": "false"], cache: &cache)
        #expect(r.mcpSplit == nil)
        #expect(r.items.filter { $0.category == .mcpTools }.allSatisfy { $0.toolLoading == nil && !$0.deferred })
        // And a Claude Code project with no server has no split to state.
        #expect(Deferred.items([], bench: [:], claude: Deferred.claude(dir)).mcpSplit == nil)
    }

    /// The MCP inspector's Loading row and the Doctor's schema-size finding read the decision the stack charged, project
    /// by project: before, both said "defers" for every Claude Code server whatever the setting.
    @Test func theLoadingRowAndTheSchemaFindingFollowTheStack() {
        func forecast(_ project: String, env: [String: Any]) -> ContextForecast {
            let r = Deferred.items([Deferred.linear], bench: Deferred.linearBench, claude: Deferred.claude(Deferred.home("row-\(project.count)"), env: env),
                                   project: project)
            var f = ContextForecast(agent: .claude, projectPath: project, items: r.items, contextWindow: 200_000, measuredFirstTurn: [],
                                    culledSkills: [], truncatedSkillDescriptions: [], skillListingChars: 0, skillListingBudgetChars: 0)
            f.mcpSplit = r.mcpSplit
            return f
        }
        let on = forecast("/fixture/a", env: [:]), off = forecast("/fixture/bb", env: ["ENABLE_TOOL_SEARCH": "false"])
        let row = { (fs: [ContextForecast]) in DeferredToolsCopy.loadingRow(Deferred.linear, forecasts: Dictionary(uniqueKeysWithValues: fs.map { ($0.key, $0) })) }
        #expect(row([on]) == "Claude Code defers tool schemas (tool search); only names stay in context")
        #expect(row([off]) == "Claude Code sends every tool schema with each request (estimated from your settings)")
        #expect(row([on, off]) == "Claude Code sends every tool schema in 1 project and defers them in 1; each project's context stack says why")
        #expect(row([]).hasPrefix("Claude Code defers tool schemas (tool search) unless tool search is off"))
        #expect(ContextForecaster.claudeLoading(of: Deferred.linear.id, in: [off.key: off]).map(\.mode) == [.sent])
        #expect(ContextForecaster.claudeLoading(of: "elsewhere", in: [off.key: off]).isEmpty)
    }

    /// The Doctor's "adds ≈6.0K tokens of tool schemas to every request" holds for a Claude Code server only where a stack
    /// sent it in full; deferred, only its names are in each request.
    @Test func theSchemaFindingAppliesWhereTheStackSentTheServerInFull() async {
        let big = Deferred.server("big")
        let bench = [big.id: Deferred.bench(big, tools: 60)]
        func findings(_ env: [String: Any]?) async -> [DoctorFinding] {
            var forecasts: [String: ContextForecast] = [:]
            if let env {
                let r = Deferred.items([big], bench: bench, claude: Deferred.claude(Deferred.home("finding-\(env.count)"), env: env))
                let f = ContextForecast(agent: .claude, projectPath: Deferred.project, items: r.items, contextWindow: 200_000, measuredFirstTurn: [],
                                        culledSkills: [], truncatedSkillDescriptions: [], skillListingChars: 0, skillListingBudgetChars: 0)
                forecasts[f.key] = f
            }
            var inventory = Inventory()
            inventory.mcpServers = [big]
            return await DoctorEngine().diagnose(inventory: inventory, sessions: SessionIndex(), forecasts: forecasts, bench: bench,
                                                 disk: DiskReport(), environment: [:])
        }
        let id = "mcp.bench.tokens.\(big.id)"
        let sent = await findings(["ENABLE_TOOL_SEARCH": "false"]), deferred = await findings([:]), unplanned = await findings(nil)
        #expect(sent.contains { $0.id == id }, "sent in full: every request carries the schemas")
        #expect(!deferred.contains { $0.id == id }, "deferred: only the names")
        #expect(!unplanned.contains { $0.id == id }, "no stack charged it")
    }
}

// MARK: - The whole forecast: the record from the index, and the floor

@Suite(.sandboxedWrites)
struct DeferredToolsAllForecastsTests {
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private let path = "/var/data/deferred-atlas"

    private func session(_ id: String, firstTurn: Int?, at offset: Double, deferred: DeferredToolNames?, isSubagent: Bool = false,
                         parent: String? = nil) -> SessionRecord {
        var s = SessionRecord(agent: .claude, sessionId: id, projectPath: path, title: id, firstPrompt: "",
                              startedAt: t0.addingTimeInterval(offset), endedAt: t0.addingTimeInterval(offset), models: [], usage: TokenUsage(input: 10),
                              costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: firstTurn,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)", transcriptBytes: 0,
                              cliVersion: "2.1.294", gitBranch: nil, isSubagent: isSubagent, source: nil, resumeCommand: nil)
        s.deferredTools = deferred
        s.parentSessionId = parent
        return s
    }

    private func inventory() -> Inventory {
        var inv = Inventory()
        inv.agents = [AgentStatus(kind: .claude, homeExists: true, cliPath: nil, version: "2.1.294", homePath: "/tmp/fixture", dataSizeBytes: 0, lastActivity: nil)]
        inv.projects = [ProjectRecord(path: path, name: "deferred-atlas", exists: true, isGitRepo: false, agents: [:], localSkillCount: 0,
                                      localAgentCount: 0, localCommandCount: 0, localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                                      hasProjectMCPJson: false, lastUsed: nil)]
        inv.mcpServers = [Deferred.linear]
        return inv
    }

    /// The index's own records, newest first, sub-agents and spawned runs left out; a newer session that recorded
    /// nothing still counts in "your last 2 sessions".
    @Test func theForecastReadsTheProjectsSessionsFromTheIndex() throws {
        var idx = SessionIndex()
        idx.sessions = [
            session("old", firstTurn: 30_000, at: 0, deferred: DeferredToolNames(deferred: Deferred.linearNames)),
            session("new", firstTurn: 31_000, at: 60, deferred: nil),
            session("sub", firstTurn: 9_000, at: 120, deferred: DeferredToolNames(sent: Deferred.linearNames), isSubagent: true),
            session("child", firstTurn: 9_000, at: 130, deferred: DeferredToolNames(sent: Deferred.linearNames), parent: "new"),
        ]
        let out = ContextForecaster.forecastAll(inventory: inventory(), sessions: idx, bench: Deferred.linearBench, claudeWindow: 200_000, environment: [:])
        let f = try #require(out[ContextForecast.key(agent: .claude, projectPath: path)])
        let split = try #require(f.mcpSplit)
        #expect(split.isMeasured && split.sessions == 2 && split.deferredTools == 3)
        #expect(f.items.contains { $0.label == "linear tool names" && $0.toolLoading == MCPToolLoading(mode: .deferred, measured: true) })
    }

    /// Newest first by start, the later of two that share an instant counting as the newer, at most twelve.
    @Test func newestFirstKeepsTheIndexOrderForTies() {
        let a = DeferredToolNames(deferred: ["a"]), b = DeferredToolNames(deferred: ["b"]), c = DeferredToolNames(deferred: ["c"])
        let out = ContextForecaster.newestFirst([(startedAt: Optional(t0), names: Optional(a)),
                                                 (startedAt: Optional(t0.addingTimeInterval(5)), names: Optional(b)),
                                                 (startedAt: Optional(t0.addingTimeInterval(5)), names: Optional(c)),
                                                 (startedAt: nil, names: nil)])
        #expect(out == [c, b, a, nil])
        let many = (0..<20).map { (startedAt: Optional(t0.addingTimeInterval(Double($0))), names: Optional(DeferredToolNames(deferred: ["n\($0)"]))) }
        #expect(ContextForecaster.newestFirst(many).count == ContextForecaster.deferredToolSessionLimit)
        #expect(ContextForecaster.newestFirst(many).first??.deferred == ["n19"])
    }

    /// Whatever the setting says, the stack never goes below what Claude Code sends before any of it: the system
    /// prompt and built-in tools item is the same under every setting, and the total holds at least that.
    @Test func theForecastNeverGoesBelowTheBuiltInMinimum() throws {
        var idx = SessionIndex()
        idx.sessions = []
        var baselines = Set<Int>()
        for env: [String: String] in [[:], ["ENABLE_TOOL_SEARCH": "true"], ["ENABLE_TOOL_SEARCH": "false"], ["ENABLE_TOOL_SEARCH": "auto"],
                                       ["ENABLE_TOOL_SEARCH": "auto:1"], ["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1"]] {
            let out = ContextForecaster.forecastAll(inventory: inventory(), sessions: idx, bench: Deferred.linearBench, claudeWindow: 200_000, environment: env)
            let f = try #require(out[ContextForecast.key(agent: .claude, projectPath: path)])
            let baseline = try #require(f.items.first { $0.category == .systemPrompt })
            baselines.insert(baseline.tokens)
            #expect(f.estimatedTotal >= f.vendorBaseline, "\(env)")
            #expect(f.vendorBaseline >= ContextForecaster.defaultBaseline[.claude] ?? 0, "\(env)")
            #expect(f.items.filter { $0.category == .mcpTools }.allSatisfy { $0.tokens >= 0 })
        }
        #expect(baselines.count == 1, "the built-in minimum moved with the setting: \(baselines)")
    }
}

// MARK: - What the stack prints

@Suite struct DeferredToolsCopyTests {
    private func split(sent: Int = 3, deferred: Int = 41, measured: Int = 0, estimated: Int = 0, setting: ClaudeToolSearch = ClaudeToolSearch(),
                       sessions: Int = 1, announced: Int = 41) -> MCPToolSplit {
        var s = MCPToolSplit(sentTools: sent, deferredTools: deferred, measuredServers: measured, estimatedServers: estimated,
                             settingServers: estimated, sessions: measured > 0 ? sessions : 0, announcedNames: measured > 0 ? announced : 0)
        s.setting = setting
        return s
    }

    /// The plan's own words for the line and for both sources.
    @Test func theLineAndTheSourceInThePlansWords() {
        let measured = split(measured: 2)
        #expect(DeferredToolsCopy.line(measured) == "MCP tools · 3 sent, 41 deferred")
        #expect(DeferredToolsCopy.source(measured) == "From your last session in this project, which announced 41 tool names without their schemas.")
        #expect(DeferredToolsCopy.provenance(measured) == "measured")
        #expect(DeferredToolsCopy.accessibilityLabel(measured) == "MCP tools: 3 sent in full, 41 deferred, measured")
        let estimated = split(estimated: 2)
        #expect(DeferredToolsCopy.source(estimated) == "Estimated from ENABLE_TOOL_SEARCH (not set: on).")
        #expect(DeferredToolsCopy.provenance(estimated) == "estimated")
    }

    /// The stack carries the split and prints the line; a forecast with none prints nothing.
    @Test func theStackCarriesTheLine() {
        var f = ContextForecast(agent: .claude, projectPath: "/p", items: [], contextWindow: 200_000, measuredFirstTurn: [], culledSkills: [],
                                truncatedSkillDescriptions: [], skillListingChars: 0, skillListingBudgetChars: 0)
        #expect(ContextStack(f).mcpLine == nil)
        f.mcpSplit = split(measured: 1)
        #expect(ContextStack(f).mcpLine == "MCP tools · 3 sent, 41 deferred")
    }

    /// RECORD_PLAN §3 rule 3, and the voice of EXPERIENCE_PLAN §4.2: no verdict word, no "will", no exclamation mark,
    /// in any sentence this task added.
    @Test func noSentenceUsesABannedWord() {
        var sentences: [String] = []
        let settings: [ClaudeToolSearch] = [
            ClaudeToolSearch(),
            ClaudeToolSearch.resolve(["ENABLE_TOOL_SEARCH": "true"], origin: { _ in "settings.json's env" }),
            ClaudeToolSearch.resolve(["ENABLE_TOOL_SEARCH": "false"], origin: { _ in "your login environment" }),
            ClaudeToolSearch.resolve(["ENABLE_TOOL_SEARCH": "auto"]),
            ClaudeToolSearch.resolve(["ENABLE_TOOL_SEARCH": "auto:7"]),
            ClaudeToolSearch.resolve(["ENABLE_TOOL_SEARCH": "force"]),
            ClaudeToolSearch.resolve(["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1"], origin: { _ in ".claude/settings.json's env" }),
            ClaudeToolSearch.resolve(["ANTHROPIC_BASE_URL": "https://llm-proxy.example.com"]),
        ]
        for setting in settings {
            for (tokens, threshold) in [(nil, 20_000), (Optional(5_000), 20_000), (Optional(30_000), 20_000)] as [(Int?, Int)] {
                for (measured, estimated) in [(0, 1), (2, 0), (1, 3)] {
                    var s = split(measured: measured, estimated: estimated, setting: setting, sessions: 3)
                    s.autoTokens = tokens
                    s.autoThreshold = threshold
                    s.recordedSent = measured > 0 ? 2 : 0
                    s.alwaysLoad = estimated > 1 ? ["github", "docs"] : []
                    s.unsizedServers = estimated > 1 ? 1 : 0
                    s.settingDiffers = measured > 0 && estimated > 0
                    sentences += [DeferredToolsCopy.line(s), DeferredToolsCopy.source(s), DeferredToolsCopy.accessibilityLabel(s),
                                  DeferredToolsCopy.provenance(s), DeferredToolsCopy.settingPhrase(s)]
                }
            }
            for cause: ContextForecaster.SentCause? in [.recorded, .alwaysLoad, .setting, .underAutoThreshold, nil] {
                sentences.append(DeferredToolsCopy.sentNote(cause, setting: setting))
            }
        }
        sentences += [DeferredToolsCopy.namesNote(measured: true), DeferredToolsCopy.namesNote(measured: false)]
        #expect(sentences.count > 100)
        let banned = ["outage", "down", "unsafe", "dangerous", "safe", "harmless", "will"]
        for sentence in sentences {
            let words = Set(sentence.lowercased().split { !$0.isLetter }.map(String.init))
            for word in banned { #expect(!words.contains(word), "\"\(word)\" in: \(sentence)") }
            #expect(!sentence.contains("!"), "an exclamation mark in: \(sentence)")
            #expect(!sentence.isEmpty)
        }
    }
}

// MARK: - Drawn, in both appearances

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct DeferredToolsRenderTests {
    private func forecast(_ split: MCPToolSplit) -> ContextForecast {
        let items = [
            ContextItem(category: .systemPrompt, label: "Claude Code system prompt + built-in tools", tokens: 19_400, bytes: 0, path: nil,
                        note: "Calibrated from 31 measured sessions (median residual)", isEstimated: true, deferred: false),
            ContextItem(category: .instructions, label: "~/.claude/CLAUDE.md", tokens: 1_150, bytes: 0, path: nil, note: nil, isEstimated: true, deferred: false),
            ContextItem(category: .mcpTools, label: "linear (41 tools)", tokens: 9_800, bytes: 0, path: nil, note: "Deferred: loaded on demand by tool search",
                        isEstimated: true, deferred: true, toolLoading: MCPToolLoading(mode: .deferred, measured: split.isMeasured)),
            ContextItem(category: .mcpTools, label: "linear tool names", tokens: 410, bytes: 0, path: nil,
                        note: DeferredToolsCopy.namesNote(measured: split.isMeasured), isEstimated: true, deferred: false,
                        toolLoading: MCPToolLoading(mode: .deferred, measured: split.isMeasured)),
            ContextItem(category: .mcpTools, label: "github (3 tools)", tokens: 2_100, bytes: 0, path: nil,
                        note: DeferredToolsCopy.sentNote(split.isMeasured ? .recorded : .alwaysLoad, setting: split.setting),
                        isEstimated: true, deferred: false, toolLoading: MCPToolLoading(mode: .sent, measured: split.isMeasured)),
        ]
        var f = ContextForecast(agent: .claude, projectPath: "/fixture/deferred/atlas", items: items, contextWindow: 200_000,
                                measuredFirstTurn: [26_000, 26_400, 27_100], culledSkills: [], truncatedSkillDescriptions: [],
                                skillListingChars: 0, skillListingBudgetChars: 0)
        f.mcpSplit = split
        return f
    }

    /// The card with a measured split and with an estimated one, light and dark: the line under the legend, its mark,
    /// its word and its ⓘ, at the width the Projects pane gives the card.
    @Test func theLineUnderTheLegend() throws {
        let measured = MCPToolSplit(sentTools: 3, deferredTools: 41, measuredServers: 2, sessions: 1, announcedNames: 41, recordedSent: 3)
        var estimated = MCPToolSplit(sentTools: 3, deferredTools: 41, unsizedServers: 1, estimatedServers: 3, settingServers: 2)
        estimated.alwaysLoad = ["github"]
        let model = AppModel()
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        for (name, split) in [("measured", measured), ("estimated", estimated)] {
            for scheme in [ColorScheme.light, .dark] {
                let card = ContextStackCard(forecast: forecast(split), agents: [.claude], agent: .constant(.claude))
                try renderForReview(GroupBox { card }.groupBoxStyle(HerdwayCardStyle()).padding(20).environmentObject(model)
                                        .frame(maxHeight: .infinity, alignment: .top)
                                        .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 900, height: 560), name: "deferred-tools-card-\(name)-\(scheme)")
                try renderForReview(ContextStackMCPLine(split: split).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                        .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 520, height: 60), name: "deferred-tools-line-\(name)-\(scheme)")
            }
        }
    }
}
