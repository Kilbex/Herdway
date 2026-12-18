import Testing
import Foundation
@testable import Herdway

/// v1.1: Codex skill budget, quota parsing, orphan classification, drift detection, plugin manifests, error attribution.
@Suite(.sandboxedWrites)
struct CodexSkillBudgetTests {
    @Test func budgetFollowsCodexRules() {
        // 2 % of the window in tokens when the window is known (codex-rs/ext/skills/src/render.rs).
        #expect(ContextForecaster.codexSkillBudget(contextWindow: 258_400, configuredMaxTokens: nil) == .tokens(5_168))
        #expect(ContextForecaster.codexSkillBudget(contextWindow: 272_000, configuredMaxTokens: nil) == .tokens(5_440))
        // 8,000 characters when no session has reported a window.
        #expect(ContextForecaster.codexSkillBudget(contextWindow: nil, configuredMaxTokens: nil) == .characters(8_000))
        // skills.max_context_tokens wins and is capped at 10,000.
        #expect(ContextForecaster.codexSkillBudget(contextWindow: 258_400, configuredMaxTokens: 3_000) == .tokens(3_000))
        #expect(ContextForecaster.codexSkillBudget(contextWindow: 258_400, configuredMaxTokens: 50_000) == .tokens(10_000))
    }

    private func line(_ name: String, _ desc: String, rank: Int = 3) -> ContextForecaster.CodexSkillLine {
        .init(name: name, description: desc, path: "/Users/x/.codex/skills/\(name)/SKILL.md", scopeRank: rank)
    }

    @Test func everythingFitsWhenUnderBudget() {
        let lines = [line("a", "alpha skill"), line("b", "beta skill")]
        let alloc = ContextForecaster.codexAllocate(lines, budget: .characters(8_000))
        #expect(alloc == [.chars(11), .chars(10)])
    }

    @Test func descriptionsAreShortenedEvenlyNotLeastUsedFirst() {
        let lines = [line("a", String(repeating: "x", count: 400)), line("b", String(repeating: "y", count: 400)), line("c", String(repeating: "z", count: 400))]
        // Name lines alone cost about 50 chars each; leave room for roughly 100 description chars per skill.
        let alloc = ContextForecaster.codexAllocate(lines, budget: .characters(460))
        guard case .chars(let a) = alloc[0], case .chars(let b) = alloc[1], case .chars(let c) = alloc[2] else { Issue.record("expected chars allocations"); return }
        #expect(a > 0 && b > 0 && c > 0)
        #expect(abs(a - b) <= 1 && abs(b - c) <= 1)       // fair share, one char per skill per round
        #expect(a < 400)                                   // shortened
        let used = zip(lines, [a, b, c]).reduce(0) { $0 + $1.0.render(descriptionChars: $1.1).count }
        #expect(used <= 460)
    }

    /// A token is four bytes, so a shortened line can take the characters that fit in the token it has already
    /// paid for even once the budget is spent — and codex-rs's loop keeps going until no line can. Stopping at a
    /// spent budget left five of this Mac's nine shortened lines one to three characters short of Codex's.
    @Test func aShortenedLineKeepsTheCharactersItHasPaidFor() {
        let lines = (0..<5).map { line("skill\($0)", String(repeating: "d", count: 300 + $0)) }
        var checked = 0
        for limit in 100...400 {
            let budget = ContextForecaster.CodexSkillBudget.tokens(limit)
            let alloc = ContextForecaster.codexAllocate(lines, budget: budget)
            for (l, a) in zip(lines, alloc) {
                guard case .chars(let n) = a, n < l.description.count else { continue }
                checked += 1
                #expect(budget.cost(l.render(descriptionChars: n + 1)) > budget.cost(l.render(descriptionChars: n)),
                        "at \(limit) tokens \(l.name) stopped at \(n) characters with the next one already paid for")
            }
        }
        #expect(checked > 100)
    }

    @Test func trailingSkillsAreOmittedWhenEvenNamesDoNotFit() {
        let lines = (0..<10).map { line("skill\($0)", "d") }
        let alloc = ContextForecaster.codexAllocate(lines, budget: .characters(150))
        #expect(alloc.first == .chars(0))
        #expect(alloc.last == .omitted)
        #expect(alloc.filter { $0 == .omitted }.count >= 6)
    }

    @Test func tokenCostRoundsUpBytesOverFour() {
        let b = ContextForecaster.CodexSkillBudget.tokens(100)
        #expect(b.cost("abcd") == 1)
        #expect(b.cost("abcde") == 2)
    }

    // Codex also renders the listing with its paths shortened against a table of roots, and keeps whichever of
    // the two includes more, shortens less and costs less. This Mac's newest session was aliased: 9 descriptions
    // shortened where whole paths would have shortened 21. The fixtures below are codex-rs's own
    // (`render_tests.rs` at 0.155), with the output it asserts.

    private func rooted(_ name: String, _ desc: String, root: String, path: String? = nil) -> ContextForecaster.CodexSkillLine {
        .init(name: name, description: desc, path: path ?? "\(root)/\(name)/SKILL.md", scopeRank: 3, root: root, rootRank: 2)
    }

    /// `host_only_prompts_preserve_existing_behavior_with_and_without_aliases`, at `Characters(200)`.
    @Test func underPressureTheListingShortensItsPaths() {
        let root = "/Users/test/.codex/plugins/cache/openai-curated/host-plugin/1.0.0/skills-with-a-long-shared-root"
        let lines = [rooted("alpha", "Alpha skill.", root: root), rooted("beta", "Beta skill.", root: root), rooted("gamma", "Gamma skill.", root: root)]
        let listing = ContextForecaster.codexListing(lines, budget: .characters(200))
        #expect(listing.rootLines == ["- `r0` = `\(root)`"])
        #expect(listing.lines.map { $0.render(descriptionChars: nil) } == [
            "- alpha: Alpha skill. (file: r0/alpha/SKILL.md)\n",
            "- beta: Beta skill. (file: r0/beta/SKILL.md)\n",
            "- gamma: Gamma skill. (file: r0/gamma/SKILL.md)\n",
        ])
        #expect(listing.shortenedChars == 0 && listing.omitted == 0)
        // Here the table comes out 40 characters cheaper than nothing, since the aliased intro is the shorter,
        // and codex-rs's `saturating_sub` makes that zero instead of handing the 40 to the descriptions.
        let longer = ["alpha", "beta", "gamma"].map { rooted($0, String(repeating: "d", count: 40), root: root) }
        let tight = ContextForecaster.codexListing(longer, budget: .characters(200))
        #expect(tight.tableCost == 0)
        #expect(tight.cost(.characters(200)) <= 200)
        #expect(tight.shortenedChars > 0)
    }

    /// `path_aliases_are_used_without_budget_pressure_when_they_reduce_prompt_size`.
    @Test func withRoomToSpareTheShorterListingStillWins() {
        let root = "/Users/test/.codex/plugins/cache/openai-curated/example/hash/skills"
        let listing = ContextForecaster.codexListing([rooted("alpha", "Alpha skill.", root: root), rooted("beta", "Beta skill.", root: root)],
                                                     budget: .characters(Int.max))
        #expect(listing.rootLines == ["- `r0` = `\(root)`"])
        #expect(listing.lines.first?.locator == "r0/alpha/SKILL.md")
        #expect(listing.shortenedChars == 0)
    }

    /// The listing is budgeted against the model's own window, not the usable part a session records:
    /// `context_window` from Codex's `models_cache.json`, which `model_context_window` in `config.toml` replaces up
    /// to the model's maximum.
    @Test func theBudgetWindowIsTheModelsOwn() throws {
        let root = TestSandbox.tempDirectory("codex-models-cache")
        try #"{"models":[{"slug":"gpt-6-astra","context_window":272000,"max_context_window":872000,"effective_context_window_percent":95},{"slug":"small","max_context_window":128000}]}"#
            .write(to: root.appending(path: "models_cache.json"), atomically: true, encoding: .utf8)
        func config(_ text: String) -> CodexConfig { CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: text) }
        #expect(config("").resolvedContextWindow(model: "gpt-6-astra") == 272_000)
        #expect(config("").resolvedContextWindow(model: "small") == 128_000)
        #expect(config("").resolvedContextWindow(model: "unknown") == nil)
        #expect(config("model_context_window = 400000\n").resolvedContextWindow(model: "gpt-6-astra") == 400_000)
        #expect(config("model_context_window = 2000000\n").resolvedContextWindow(model: "gpt-6-astra") == 872_000)
        #expect(ContextForecaster.codexSkillBudget(contextWindow: 272_000, configuredMaxTokens: nil) == .tokens(5_440))
        // The window a session recorded — 95 % of the model's — is the fallback, not the answer.
        #expect(ContextForecaster.codexSkillWindow(codex: config("model = \"gpt-6-astra\"\n"), recordedWindow: 258_400, recordedModel: nil) == 272_000)
        #expect(ContextForecaster.codexSkillWindow(codex: config(""), recordedWindow: 258_400, recordedModel: "gpt-6-astra") == 272_000)
        #expect(ContextForecaster.codexSkillWindow(codex: config(""), recordedWindow: 258_400, recordedModel: "unknown") == 258_400)
    }

    /// `singleton_plugin_versions_share_the_marketplace_alias_root`: a plugin with one skill shares its
    /// marketplace's folder as a root.
    @Test func singleSkillPluginsShareTheirMarketplaceRoot() {
        let market = "/tmp/x/plugins/cache/openai-curated"
        let lines = [("github", "hash123"), ("slack", "hash456")].map { plugin, version in
            rooted(plugin, "\(plugin) skill.", root: "\(market)/\(plugin)/\(version)/skills")
        }
        #expect(ContextForecaster.codexAliasRoots(lines) == [market])
        let listing = ContextForecaster.codexAliasedListing(lines, budget: .characters(8_000))
        #expect(listing?.lines.map(\.locator) == ["r0/github/hash123/skills/github/SKILL.md", "r0/slack/hash456/skills/slack/SKILL.md"])
    }

    /// `truncate_catalog_skill_description`: the first 1,021 characters and "...".
    @Test func overlongDescriptionsAreCutTheWayCodexCutsThem() {
        #expect(ContextForecaster.codexCatalogDescription(String(repeating: "a", count: 1_024)).count == 1_024)
        let cut = ContextForecaster.codexCatalogDescription(String(repeating: "a", count: 1_500))
        #expect(cut.count == 1_024)
        #expect(cut.hasSuffix("aaa..."))
    }

    @Test func versionComparison() {
        #expect(DoctorEngine.version("0.148.0", atLeast: "0.120.0"))
        #expect(DoctorEngine.version("0.120.0-beta", atLeast: "0.120.0"))
        #expect(!DoctorEngine.version("0.99.9", atLeast: "0.120.0"))
    }
}

/// `policy.allow_implicit_invocation: false` in a skill's `agents/openai.yaml` keeps it out of the listing Codex
/// shows the model — Codex's counterpart to `disable-model-invocation`. The forecast counted such skills anyway:
/// on this Mac `review-agent`, which recent rollouts leave out while listing its siblings.
@Suite(.sandboxedWrites)
struct CodexImplicitInvocationTests {
    private func skill(_ name: String, openaiYAML: String?, visibleTo: Set<AgentKind> = [.codex]) throws -> SkillRecord {
        let root = TestSandbox.tempDirectory("codex-policy")
        let dir = root.appending(path: "skills/\(name)")
        try FileManager.default.createDirectory(at: dir.appending(path: "agents"), withIntermediateDirectories: true)
        let file = dir.appending(path: "SKILL.md")
        try "---\nname: \(name)\ndescription: Reviews code changes when asked.\n---\n\nBody.\n".write(to: file, atomically: true, encoding: .utf8)
        if let openaiYAML { try openaiYAML.write(to: dir.appending(path: "agents/openai.yaml"), atomically: true, encoding: .utf8) }
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: "")
        let location = SkillLocation(url: root.appending(path: "skills"), scope: .user, owner: visibleTo.first, visibleTo: visibleTo,
                                     projectPath: nil, pluginId: nil, disabledReason: nil)
        return try #require(SkillScanner.parse(dir: dir, skillFile: file, location: location, claude: claude, codex: codex, lock: [:]))
    }

    @Test func aYAMLFalseMakesTheSkillManualOnly() throws {
        let s = try skill("review-agent", openaiYAML: "interface:\n  display_name: \"Review Agent\"\n  default_prompt: \"Use $review-agent to review.\"\npolicy:\n  allow_implicit_invocation: false\n")
        #expect(!s.allowImplicitInvocation)
        #expect(!s.enabledState.isEnabled, "\(s.enabledState)")
        #expect(s.enabledState.label.contains("agents/openai.yaml"), "\(s.enabledState)")
    }

    @Test func anythingElseKeepsCodexsDefault() throws {
        let files: [String?] = [nil, "interface:\n  display_name: \"X\"\n", "policy:\n  allow_implicit_invocation: true\n",
                                "policy:\n  allow_implicit_invocation: \"false\"\n", "policy: false\n", "policy: [\n"]
        for yaml in files {
            let s = try skill("plain", openaiYAML: yaml)
            #expect(s.allowImplicitInvocation, "\(yaml ?? "no file")")
            #expect(s.enabledState == .enabled, "\(yaml ?? "no file")")
        }
    }

    /// The file is Codex's alone: a copy of the skill in a folder only Claude Code reads is listed there as usual.
    @Test func aFolderCodexDoesNotReadIsNotHeldByIt() throws {
        let s = try skill("review-agent", openaiYAML: "policy:\n  allow_implicit_invocation: false\n", visibleTo: [.claude])
        #expect(s.enabledState == .enabled, "\(s.enabledState)")
    }

    @Test func theCodexListingLeavesItOut() throws {
        var inv = Inventory()
        inv.skills = [try skill("review-agent", openaiYAML: "policy:\n  allow_implicit_invocation: false\n"),
                      try skill("skill-creator", openaiYAML: "interface:\n  display_name: \"Skill Creator\"\n")]
        let root = TestSandbox.tempDirectory("codex-listing")
        var cache = ContextForecaster.FileTokenCache()
        let r = ContextForecaster.projectItems(agent: .codex, project: "/fixture/p", inv: inv, bench: [:],
                                               claude: ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:]),
                                               codex: CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: ""),
                                               claudeWindow: 200_000, codexWindow: 272_000, cache: &cache)
        #expect(r.items.filter { $0.category == .skills }.map(\.label) == ["skill-creator"])
    }
}

/// Codex loads plugins from two places, and Herdway read one. Beside `[plugins]` in `config.toml`, a sign-in through
/// Codex's backend loads every plugin installed on the ChatGPT account, from its folder in the plugin cache, with
/// its state taken from the account (codex-rs 0.148 `merge_configured_plugins_with_remote_installed`). Herdway
/// counted a plugin as enabled only when `config.toml` had an entry for it, so `data-analytics@openai-curated-remote`
/// — no entry, 15 skills in Codex's own listing on this Mac — and three more like it were left out of the skill
/// inventory and the Codex budget forecast altogether.
@Suite(.sandboxedWrites)
struct CodexPluginPolicyTests {
    private let remote = "data-analytics@openai-curated-remote"

    private func policy(usesBackend: Bool? = true, remotePlugin: Bool = true, plugins: Bool = true,
                        configured: [String: [String: TOMLValue]] = [:], installed: Set<String>) -> CodexPluginPolicy {
        CodexPluginPolicy(pluginsFeature: plugins, remotePluginFeature: remotePlugin, usesBackend: usesBackend,
                          configured: configured, installed: installed)
    }

    @Test func anAccountInstalledPluginHasUnknownAccountState() {
        let d = policy(installed: [remote]).decide(remote)
        #expect(!d.enabled && d.unknown)
        #expect(!d.configSwitches, "Codex ignores config.toml for it, so Herdway must not offer that switch")
        #expect(d.reason.contains("ChatGPT account"))
    }

    /// The account decides, not the file: `merge_remote_plugin_config` replaces the configured entry and keeps only
    /// its MCP policy.
    @Test func configTomlDoesNotSwitchAnAccountPlugin() {
        let d = policy(configured: [remote: ["enabled": .bool(false)]], installed: [remote]).decide(remote)
        #expect(!d.enabled && d.unknown)
        #expect(!d.configSwitches)
    }

    /// Codex deletes the folder of a plugin the account no longer lists, so no folder is no install.
    @Test func anAccountPluginWithNoFolderIsNotLoaded() {
        #expect(!policy(configured: [remote: [:]], installed: []).decide(remote).enabled)
    }

    /// With the account's catalog active, `configured_plugins.retain` drops every `openai-curated` entry. Turn the
    /// catalog off and the file's entry decides again — and a listed, installed curated copy shadows the account's.
    @Test func curatedEntriesGiveWayToTheAccountCatalog() {
        let local = "github@openai-curated", account = "github@openai-curated-remote"
        let configured: [String: [String: TOMLValue]] = [local: ["enabled": .bool(true)]]
        let installed: Set<String> = [local, account]
        let on = policy(configured: configured, installed: installed)
        #expect(!on.decide(local).enabled)
        #expect(!on.decide(local).configSwitches)
        #expect(!on.decide(account).enabled && on.decide(account).unknown)
        let off = policy(remotePlugin: false, configured: configured, installed: installed)
        #expect(off.decide(local).enabled)
        #expect(off.decide(local).configSwitches)
        #expect(!off.decide(account).enabled)
    }

    /// `resolve_loaded_plugins_for_auth`: an API key loads neither curated marketplace, and no account is fetched.
    @Test func anAPIKeySignInLoadsNoCuratedOrAccountPlugin() {
        let bundled = "latex@openai-bundled", curated = "expo@openai-curated", shared = "deck@workspace-directory"
        let p = policy(usesBackend: false,
                       configured: [bundled: ["enabled": .bool(true)], curated: ["enabled": .bool(true)]],
                       installed: [remote, bundled, curated, shared])
        #expect(!p.decide(remote).enabled)
        #expect(!p.decide(curated).enabled)
        #expect(!p.decide(shared).enabled)
        #expect(p.decide(bundled).enabled)
        #expect(!p.remoteCatalogActive)
    }

    /// The rule Herdway used to apply to everything still holds for everything else.
    @Test func otherMarketplacesStillNeedAnEntry() {
        let listed = "latex@openai-bundled", unlisted = "browser@openai-bundled", off = "pdf@openai-primary-runtime"
        let p = policy(configured: [listed: [:], off: ["enabled": .bool(false)]], installed: [listed, unlisted, off])
        #expect(p.decide(listed).enabled, "an entry with no `enabled` key is on, as `default_enabled` makes it")
        #expect(!p.decide(unlisted).enabled)
        #expect(p.decide(unlisted).configSwitches)
        #expect(!p.decide(off).enabled)
        #expect(!policy(usesBackend: true, installed: ["x@openai-api-curated"]).decide("x@openai-api-curated").enabled)
    }

    @Test func thePluginsFeatureOffLoadsNothing() {
        let p = policy(plugins: false, configured: ["latex@openai-bundled": [:]], installed: [remote, "latex@openai-bundled"])
        #expect(!p.decide(remote).enabled)
        #expect(!p.decide("latex@openai-bundled").enabled)
    }

    /// A cache can outlive the sign-in that downloaded it. Missing authentication remains unknown.
    @Test func aDownloadedAccountPluginDoesNotProveTheCurrentSignIn() {
        let root = TestSandbox.tempDirectory("codex-noauth")
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path,
                                text: "[plugins.\"github@openai-curated\"]\nenabled = true\n")
        let p = CodexPluginPolicy(config: codex, installed: [remote, "github@openai-curated"])
        #expect(p.usesBackend == nil)
        #expect(!p.decide(remote).enabled && p.decide(remote).unknown)
        #expect(!CodexPluginPolicy(config: codex, installed: ["github@openai-curated"]).remoteCatalogActive)
    }

    /// `auth.json` holds the credentials, so the mode is read without decoding them — and resolved the way codex-rs
    /// resolves a file that names none.
    @Test func theSignInIsReadFromAuthJSON() {
        func mode(_ json: String) -> String? { CodexConfig.authMode(in: Data(json.utf8)) }
        #expect(mode(#"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"id_token":"a.b.c","account_id":"x"}}"#) == "chatgpt")
        #expect(mode(#"{"auth_mode":"apikey","OPENAI_API_KEY":"sk-test"}"#) == "apikey")
        #expect(mode(#"{"OPENAI_API_KEY":"sk-test"}"#) == "apikey")
        #expect(mode(#"{"OPENAI_API_KEY":null,"tokens":{"access_token":"t"}}"#) == "chatgpt")
        #expect(mode(#"{"personal_access_token":"pat","OPENAI_API_KEY":"sk-test"}"#) == "personalAccessToken")
        #expect(mode(#"{"bedrock_api_key":{"key":"k"}}"#) == "bedrockApiKey")
        #expect(mode(#"  {"tokens":{"access_token":"has \"auth_mode\": inside"}}"#) == "chatgpt")
        #expect(mode("not json") == nil)
        #expect(CodexConfig.authMode(in: nil) == nil)
        #expect(CodexConfig.usesCodexBackend("chatgpt") == true)
        #expect(CodexConfig.usesCodexBackend("personalAccessToken") == true)
        #expect(CodexConfig.usesCodexBackend("apikey") == false)
        #expect(CodexConfig.usesCodexBackend("bedrockApiKey") == false)
        #expect(CodexConfig.usesCodexBackend("somethingNew") == nil)
    }

    /// Codex lists a plugin's skills under the plugin's name — `data-analytics:build-report`, 34 such lines in this
    /// Mac's newest rollout — and the namespace is part of every line the budget is charged for.
    @Test func aPluginSkillIsListedUnderItsPluginsName() throws {
        let root = TestSandbox.tempDirectory("codex-plugin-skill")
        let skills = root.appending(path: "plugins/cache/openai-curated-remote/data-analytics/1.0.9/skills")
        let dir = skills.appending(path: "build-report")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "SKILL.md")
        try "---\nname: build-report\ndescription: Build polished analytical reports.\n---\n\nBody.\n".write(to: file, atomically: true, encoding: .utf8)
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: "")
        let location = SkillLocation(url: skills, scope: .plugin, owner: .codex, visibleTo: [.codex], projectPath: nil,
                                     pluginId: remote, disabledReason: nil)
        var inv = Inventory()
        inv.skills = [try #require(SkillScanner.parse(dir: dir, skillFile: file, location: location, claude: claude, codex: codex, lock: [:]))]
        // Namespace rendering is independent of account-state discovery. Supply an explicitly known parent
        // for this renderer fixture; absent or account-controlled parents are covered by CapabilityStateTests.
        inv.plugins = [PluginRecord(agent: .codex, identifier: remote, name: "data-analytics", enabled: true, sizeBytes: 0,
            skillCount: 1, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])]
        var cache = ContextForecaster.FileTokenCache()
        let r = ContextForecaster.projectItems(agent: .codex, project: "/fixture/p", inv: inv, bench: [:], claude: claude, codex: codex,
                                               claudeWindow: 200_000, codexWindow: 272_000, cache: &cache)
        #expect(r.items.filter { $0.category == .skills }.map(\.label) == ["data-analytics:build-report"])
        #expect(ContextForecaster.codexListedName(inv.skills[0]) == "data-analytics:build-report")
    }

    /// The inspector offers a `config.toml` switch only where Codex would honour it.
    @Test func anAccountPluginIsNotOfferedAConfigSwitch() {
        var record = PluginRecord(agent: .codex, identifier: remote, name: "Data", marketplace: "openai-curated-remote", version: "1.0.9",
                                  path: "/fixture/plugins/cache/openai-curated-remote/data-analytics/1.0.9", enabled: true, enabledScope: .user,
                                  sizeBytes: 0, skillCount: 20, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0,
                                  description: nil, usageCount: 0, lastUsed: nil, modified: nil, isCached: true, issues: [])
        record.configSwitches = false
        #expect(PluginInspector.codexSwitch(for: record) == nil)
        record.configSwitches = true
        #expect(PluginInspector.codexSwitch(for: record) != nil)
    }
}

@Suite(.sandboxedWrites)
struct QuotaTests {
    @Test func parsesClaudeCachedUtilization() {
        let d: [String: Any] = ["fetchedAtMs": 1_788_598_160_252.0, "utilization": [
            "five_hour": ["utilization": 48, "resets_at": "2026-09-05T11:10:00.397794+00:00"],
            "seven_day": ["utilization": 13.0, "resets_at": "2026-09-06T07:00:00.397814+00:00"],
            "seven_day_opus": NSNull(),
        ]]
        let w = QuotaReader.parseClaude(d, source: "~/.claude.json")
        #expect(w.count == 2)
        let five = w.first { $0.label == "5-hour" }
        #expect(five?.usedPercent == 48)
        #expect(five?.windowSeconds == 18_000.0)
        #expect(five?.resetsAt != nil)
        #expect(five?.windowStart.map { $0 < five!.resetsAt! } == true)
        #expect(five?.fetchedAt?.timeIntervalSince1970 == 1_788_598_160.252)
    }

    @Test func parsesCodexRateLimits() {
        let rl: [String: Any] = ["limit_id": "codex", "primary": ["used_percent": 94.0, "window_minutes": 10080, "resets_at": 1_789_112_559], "secondary": NSNull(), "plan_type": "pro"]
        let w = QuotaReader.parseCodexRateLimits(rl, fetchedAt: Date(timeIntervalSince1970: 1_788_598_000), source: "rollout.jsonl")
        #expect(w.count == 1)
        #expect(w[0].label == "Weekly")
        #expect(w[0].usedPercent == 94)
        #expect(w[0].plan == "pro")
        #expect(w[0].resetsAt == Date(timeIntervalSince1970: 1_789_112_559))
        #expect(w[0].windowSeconds == 604_800.0)
    }
}

@Suite(.sandboxedWrites)
struct OrphanTests {
    private func proc(_ pid: Int32, ppid: Int32, _ cmd: String) -> LiveProcess {
        LiveProcess(pid: pid, ppid: ppid, cpuPercent: 0, rssBytes: 50_000_000, elapsedSeconds: 3600, command: cmd, executable: String(cmd.split(separator: " ").first ?? ""), agent: nil, role: .unknown, matchedMCPServer: nil, children: [], depth: 0)
    }
    private func server(_ name: String, command: String, args: [String], resolved: String?) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio, command: command, args: args, envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: "/x", startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: resolved, commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    @Test func reparentedServersAreOrphansAndMatchedToConfig() {
        let servers = [server("context7", command: "npx", args: ["-y", "@upstash/context7-mcp"], resolved: "/opt/homebrew/bin/npx")]
        let procs = [
            proc(100, ppid: 1, "node /Users/x/.npm/_npx/abc/node_modules/.bin/context7-mcp"),       // orphan, matched by heuristic name
            proc(101, ppid: 1, "/opt/homebrew/bin/npx -y @upstash/context7-mcp"),                     // orphan, matched by config
            proc(102, ppid: 1, "/usr/bin/python3 -m some_random_module"),                             // not MCP
            proc(103, ppid: 200, "node /x/mcp-server.js"),                                            // parent alive (200) → not orphan
            proc(200, ppid: 1, "/Applications/Cursor.app/Contents/MacOS/Cursor"),
        ]
        // Every fixture pid reads its stdin from an agent's channel; the pids themselves are not real processes.
        let o = ProcessMonitor.orphans(in: procs, servers: servers, selfPid: 999, readsStdinFromAChannel: { _ in true })
        #expect(Set(o.map(\.pid)) == [100, 101])
        #expect(o.first { $0.pid == 101 }?.matchedMCPServer == "context7")
        #expect(o.first { $0.pid == 101 }?.agent == .claude)
        #expect(o.allSatisfy { $0.isOrphan && $0.role == .mcpServer })
    }

    @Test func herdwayOwnBenchChildrenAreNeverOrphans() {
        let procs = [proc(300, ppid: 1, "node /x/mcp-server.js")]
        #expect(ProcessMonitor.orphans(in: procs, servers: [], selfPid: 300).isEmpty)
    }

    @Test func terminatorRefusesMismatchedCommand() async {
        // pid 1 is launchd; the guard rejects it before any signal.
        await #expect(throws: (any Error).self) { try await ProcessTerminator.terminate([(1, "/sbin/launchd")]) }
        // A pid that exists but runs a different command than expected must not be signalled.
        let me = ProcessInfo.processInfo.processIdentifier
        await #expect(throws: (any Error).self) { try await ProcessTerminator.terminate([(me, "not-the-real-command")]) }
        // A batch reports every rejection rather than stopping at the first.
        await #expect(throws: (any Error).self) { try await ProcessTerminator.terminate([(1, "/sbin/launchd"), (me, "not-the-real-command")]) }
    }
}

@Suite(.sandboxedWrites)
struct DriftTests {
    private func project(claude: String, agents: String) -> String {
        let dir = TestSandbox.tempDirectory("drift")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? claude.write(to: dir.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)
        try? agents.write(to: dir.appending(path: "AGENTS.md"), atomically: true, encoding: .utf8)
        return dir.path
    }
    private func records(_ path: String) -> [InstructionFileRecord] {
        [InstructionScanner.record(URL(fileURLWithPath: path).appending(path: "CLAUDE.md"), kind: .claudeMd, loadedBy: [.claude], projectPath: path)!,
         InstructionScanner.record(URL(fileURLWithPath: path).appending(path: "AGENTS.md"), kind: .agentsMd, loadedBy: [.codex], projectPath: path)!]
    }

    @Test func differingFilesWithoutBridgeAreReported() {
        let p = project(claude: "# Rules\nUse tabs.\n", agents: "# Rules\nUse spaces.\n")
        let f = DoctorEngine.driftFindings(files: records(p))
        #expect(f.count == 1)
        #expect(f.first?.fixes.contains { if case .writeFile(let path, let c) = $0.kind { return path.hasSuffix("CLAUDE.md") && c == "@AGENTS.md\n" } else { return false } } == true)
    }

    @Test func identicalOrBridgedFilesAreNotReported() {
        let same = project(claude: "# Rules\nUse tabs.\n\n", agents: "# Rules\n  Use tabs.\n")   // whitespace-only differences are not drift
        #expect(DoctorEngine.driftFindings(files: records(same)).isEmpty)
        let bridged = project(claude: "@AGENTS.md\n", agents: "# Rules\nUse spaces.\n")
        #expect(DoctorEngine.driftFindings(files: records(bridged)).isEmpty)
    }
}

@Suite(.sandboxedWrites)
struct PluginManifestTests {
    @Test func readsAgentPlugins10LayoutWithRootManifestAndMcpJson() throws {
        let root = TestSandbox.tempDirectory("plugin")
        try FileManager.default.createDirectory(at: root.appending(path: "skills/hello"), withIntermediateDirectories: true)
        try "---\nname: hello\ndescription: Say hello\n---\nHi".write(to: root.appending(path: "skills/hello/SKILL.md"), atomically: true, encoding: .utf8)
        try #"{"name":"demo","version":"1.2.3","description":"Demo plugin","skills":"./skills/","mcpServers":"./mcp.json"}"#.write(to: root.appending(path: "plugin.json"), atomically: true, encoding: .utf8)
        try #"{"mcpServers":{"demo-mcp":{"command":"npx","args":["-y","demo-mcp"]}}}"#.write(to: root.appending(path: "mcp.json"), atomically: true, encoding: .utf8)
        let m = try #require(PluginScanner.manifest(in: root))
        #expect(m.format == "Agent Plugins 1.0")
        let mcp = try #require(PluginScanner.mcpFile(in: root, manifest: m.dict))
        #expect(PluginScanner.mcpServers(in: mcp).keys.contains("demo-mcp"))
        let counts = PluginScanner.componentCounts(root, manifest: m.dict)
        #expect(counts.skills == 1 && counts.mcp == 1)
        let rec = PluginScanner.record(root: root, agent: .codex, identifier: "demo@local", marketplace: nil, scope: .user, projectPath: nil, installLocation: "~/.codex/plugins", enabled: true, enabledScope: .user)
        #expect(rec.version == "1.2.3" && rec.name == "demo" && rec.manifestFormat == "Agent Plugins 1.0" && rec.mcpServerCount == 1)
    }

    @Test func codexPluginLayoutStillWorks() throws {
        let root = TestSandbox.tempDirectory("plugin")
        try FileManager.default.createDirectory(at: root.appending(path: ".codex-plugin"), withIntermediateDirectories: true)
        try #"{"name":"github","version":"0.1.6","interface":{"displayName":"GitHub"}}"#.write(to: root.appending(path: ".codex-plugin/plugin.json"), atomically: true, encoding: .utf8)
        try #"{"mcpServers":{"github":{"url":"https://api.githubcopilot.com/mcp/"}}}"#.write(to: root.appending(path: ".mcp.json"), atomically: true, encoding: .utf8)
        let m = try #require(PluginScanner.manifest(in: root))
        #expect(m.format == ".codex-plugin")
        #expect(PluginScanner.mcpFile(in: root, manifest: m.dict)?.lastPathComponent == ".mcp.json")
        let rec = PluginScanner.record(root: root, agent: .codex, identifier: "github@openai-curated", marketplace: "openai-curated", scope: .user, projectPath: nil, installLocation: "cache", enabled: true, enabledScope: .user)
        #expect(rec.name == "GitHub" && rec.mcpServerCount == 1)
    }
}

@Suite(.sandboxedWrites)
struct ToolErrorAttributionTests {
    @Test func isErrorResultsAreCountedPerTool() throws {
        let dir = TestSandbox.tempDirectory("err")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "s.jsonl")
        let lines = [
            #"{"type":"assistant","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"tool_use","id":"t1","name":"mcp__ctx__search","input":{}},{"type":"tool_use","id":"t2","name":"Bash","input":{}}]}}"#,
            #"{"type":"user","sessionId":"s1","timestamp":"2026-09-01T10:00:01.000Z","message":{"role":"user","content":[{"type":"tool_result","content":"MCP error -32001: request timed out","is_error":true,"tool_use_id":"t1"},{"type":"tool_result","content":"ok","tool_use_id":"t2"}]}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let rec = try #require(ClaudeTranscripts.parse(f))
        #expect(rec.toolErrors["mcp__ctx__search"] == 1)
        #expect(rec.toolTimeouts["mcp__ctx__search"] == 1)
        #expect(rec.toolErrors["Bash"] == nil)
        var idx = SessionIndex(); idx.sessions = [rec]
        var inv = Inventory()
        inv.mcpServers = [MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: "ctx", transport: .stdio, command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: "/x", startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])]
        let u = UsageAggregator.aggregate(sessions: idx, inventory: inv)
        let key = UsageSignals.mcpKey(agent: .claude, name: "ctx")
        #expect(u.mcpUsage[key]?.errors == 1 && u.mcpUsage[key]?.calls == 1)
        let applied = UsageAggregator.apply(usage: u, to: inv)
        #expect(applied.mcpServers[0].errorCount == 1 && applied.mcpServers[0].errorRate == 1)
    }
}

/// T4: Claude Code records two hook families per session and they measure different things.
@Suite(.sandboxedWrites)
struct HookFamilyTests {
    private let heavyHooks: [String: Any] = [
        // Realistic shape from ~/.claude.json for a hook-heavy project: a per-tool-call check that costs nothing, and
        // 405 actual hook runs at 26 ms each — 10.5 s that the pre-tool family alone reported as 0.04 s.
        "pre_tool_hook_duration_ms_count": 403, "pre_tool_hook_duration_ms_avg": 0.109_181_141_439_205_96,
        "pre_tool_hook_duration_ms_p50": 0, "pre_tool_hook_duration_ms_p95": 1, "pre_tool_hook_duration_ms_p99": 1, "pre_tool_hook_duration_ms_max": 6,
        "hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041_975_308_641_977,
        "hook_duration_ms_p50": 25, "hook_duration_ms_p95": 59.8, "hook_duration_ms_p99": 95.88, "hook_duration_ms_max": 872,
    ]

    @Test func sessionIsChargedWithTheHooksItActuallyRan() throws {
        let f = HookFamilies(metrics: heavyHooks)
        let all = try #require(f.allHooks)
        let pre = try #require(f.preTool)
        #expect(abs(all.totalMs - 10_547) < 1)          // 405 × 26.04 ms
        #expect(abs(pre.totalMs - 44) < 1)              // 403 × 0.109 ms — what Herdway used to report as the whole cost
        #expect(f.charged?.totalMs == all.totalMs)
        #expect(f.chargedSource == "all hook events")
    }

    @Test func fallsBackToPreToolWhenTheAllHooksFamilyIsMissing() {
        let older = heavyHooks.filter { !$0.key.hasPrefix("hook_duration") }
        let f = HookFamilies(metrics: older)
        #expect(f.allHooks == nil)
        #expect(f.charged?.count == 403)
        #expect(f.chargedSource == "pre-tool hooks only")
    }

    @Test func absentOrEmptyMetricsProduceNoNumbers() {
        #expect(HookFamilies(metrics: nil).isEmpty)
        #expect(HookFamilies(metrics: [:]).isEmpty)
        // A zero count is not a measurement of zero cost.
        #expect(HookFamilies(metrics: ["hook_duration_ms_count": 0, "hook_duration_ms_avg": 5]).isEmpty)
    }

    /// The families are not nested on this Mac (Actives: 858 pre-tool checks, 387 hook runs), so neither may be
    /// derived from the other.
    @Test func neitherFamilyIsASubsetOfTheOther() throws {
        let actives: [String: Any] = ["pre_tool_hook_duration_ms_count": 858, "pre_tool_hook_duration_ms_avg": 0.08,
                                      "hook_duration_ms_count": 387, "hook_duration_ms_avg": 0.13]
        let f = HookFamilies(metrics: actives)
        #expect(try #require(f.preTool).count > #require(f.allHooks).count)
        #expect(f.charged?.count == 387)
    }
}

/// Regressions for readings that were reported in the wrong unit, identifiers that changed between launches,
/// and a paging loop that had no bound of its own.
@Suite(.sandboxedWrites)
struct ReportingRegressionTests {
    @Test func codexWindowsAreNamedInWholeHoursAndDays() {
        func label(_ minutes: Double) -> String? {
            QuotaReader.parseCodexRateLimits(["primary": ["used_percent": 10.0, "window_minutes": minutes]], fetchedAt: Date(), source: "x").first?.label
        }
        // 300 is Codex's 5-hour window and is present in this Mac's rollouts; it used to read "300-minute".
        #expect(label(300) == "5-hour")
        #expect(label(60) == "1-hour")
        #expect(label(1_440) == "1-day")
        #expect(label(10_080) == "Weekly")
        // Anything that is not a whole hour keeps the unit Codex reported.
        #expect(label(90) == "90-minute")
        #expect(label(30) == "30-minute")
    }

    @Test func aWindowWithNoDurationStillGetsARow() {
        let w = QuotaReader.parseCodexRateLimits(["primary": ["used_percent": 42.0]], fetchedAt: Date(), source: "x")
        #expect(w.first?.label == "Primary")
        #expect(w.first?.usedPercent == 42)
    }

    @Test func findingIdentifiersAreStableAcrossProcesses() {
        // `hashValue` is seeded per process, so the Doctor re-identified its rows on every scan and collapsed
        // whatever the user had expanded.
        #expect(DoctorEngine.stableID("a,b,c") == "205830ca5b23")
        #expect(DoctorEngine.stableID("a,b,c") != DoctorEngine.stableID("a,b,d"))
    }

    @Test func toolListingStopsWhenAServerRepeatsItsCursor() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock(); private var n = 0
            func bump() { lock.lock(); n += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let calls = Counter()
        let tools = try await MCPBench.listTools { _ in
            calls.bump(); return ["tools": [["name": "t"]], "nextCursor": "always-the-same"]
        }
        #expect(calls.value == 2)      // one page, then the repeat is recognised
        #expect(tools.count == 2)      // and ends the listing, as the agents' own clients do

        let paged = Counter()
        let two = try await MCPBench.listTools { p in
            paged.bump()
            return p["cursor"] == nil ? ["tools": [["name": "a"]], "nextCursor": "p2"] : ["tools": [["name": "b"]]]
        }
        #expect(paged.value == 2)
        #expect(two.compactMap { $0["name"] as? String } == ["a", "b"])
    }

    @Test func aShareOfNothingIsNotInfinity() {
        #expect(Format.percent(Double.infinity) == "—")
        #expect(Format.percent(Double.nan) == "—")
        #expect(Format.percent(0.5) == "50%")
    }
}

@Suite(.sandboxedWrites)
struct FixLabelTests {
    @Test func twoFilesWithTheSameNameGetDistinguishableButtons() {
        let fixes = DoctorEngine.openFileFixes(["/a/plugins/cache/openai/.mcp.json", "/b/project/.mcp.json"])
        #expect(fixes.map(\.label) == ["Open openai/.mcp.json", "Open project/.mcp.json"])
        #expect(Set(fixes.map(\.label)).count == 2)
    }

    @Test func aUniqueNameKeepsItsPlainLabel() {
        let fixes = DoctorEngine.openFileFixes(["/a/CLAUDE.md", "/b/AGENTS.md"])
        #expect(fixes.map(\.label) == ["Open CLAUDE.md", "Open AGENTS.md"])
    }
}

@Suite(.sandboxedWrites)
struct PreferencesTests {
    /// Preferences publishes its private backing struct and persists from didSet.
    /// Pin the write-through behavior across observation implementations.
    @MainActor
    @Test func changesReachUserDefaultsAndComeBack() {
        let prefs = Preferences()
        let original = prefs.sessionHistoryDays
        defer { prefs.sessionHistoryDays = original }
        prefs.sessionHistoryDays = original == 45 ? 60 : 45
        let reloaded = Preferences()
        #expect(reloaded.sessionHistoryDays == prefs.sessionHistoryDays)
        #expect(reloaded.sessionHistoryDays != original)
    }
}
