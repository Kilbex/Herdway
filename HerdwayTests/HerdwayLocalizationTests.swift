import Foundation
import MCPTareKit
import MemoPierKit
import QuotaPierKit
import Testing
@testable import Herdway

@Suite struct HerdwayLocalizationTests {
    @Test func languageParsingAndResolutionPrecedence() {
        #expect(HerdwayLanguage.parse("en") == .en)
        #expect(HerdwayLanguage.parse("en_US.UTF-8") == .en)
        #expect(HerdwayLanguage.parse("zh") == .zhHans)
        #expect(HerdwayLanguage.parse("zh_CN.UTF-8") == .zhHans)
        #expect(HerdwayLanguage.parse("zh-Hans") == .zhHans)
        #expect(HerdwayLanguage.parse("zh-TW") == .zhHant)
        #expect(HerdwayLanguage.parse("zh_HK") == .zhHant)
        #expect(HerdwayLanguage.parse("zh-Hant") == .zhHant)
        #expect(HerdwayLanguage.parse("ja_JP.UTF-8") == .ja)
        #expect(HerdwayLanguage.parse("jp") == .ja)
        #expect(HerdwayLanguage.parse("ko_KR.UTF-8") == .ko)
        #expect(HerdwayLanguage.parse("kr") == .ko)
        #expect(HerdwayLanguage.parse("es-MX") == .es)
        #expect(HerdwayLanguage.parse("fr_FR") == .fr)
        #expect(HerdwayLanguage.parse("de-DE") == .de)
        #expect(HerdwayLanguage.parse("C.UTF-8") == .en)
        #expect(HerdwayLanguage.parse("POSIX") == .en)
        #expect(HerdwayLanguage.parse("unknown-xx") == nil)

        #expect(
            HerdwayLanguage.resolve(
                explicit: "ja",
                environment: ["HERDWAY_LANG": "ko", "LANG": "fr_FR.UTF-8"],
                preferredLanguages: ["de-DE"]
            ) == .ja
        )
        #expect(
            HerdwayLanguage.resolve(
                environment: ["HERDWAY_LANG": "zh-TW", "LANG": "es_ES.UTF-8"],
                preferredLanguages: ["ja-JP"]
            ) == .zhHant
        )
        #expect(
            HerdwayLanguage.resolve(
                environment: ["LC_ALL": "C.UTF-8"],
                preferredLanguages: ["ko-KR"]
            ) == .en
        )
        #expect(
            HerdwayLanguage.resolve(
                environment: [:],
                preferredLanguages: ["ko-KR", "en-US"]
            ) == .ko
        )
        #expect(HerdwayLocalization.current == .en)
    }

    @Test func appLanguageSelectionAndPreferencesBackwardCompatibility() throws {
        #expect(AppLanguageSelection.parse(nil) == .system)
        #expect(AppLanguageSelection.parse("system") == .system)
        #expect(AppLanguageSelection.parse("zh_CN") == .zhHans)
        #expect(AppLanguageSelection.parse("ja-JP") == .ja)
        #expect(AppLanguageSelection.parse("invalid-xx") == .system)

        // Legacy saved preferences JSON without `appLanguage` decodes cleanly as `.system`.
        let legacyData = Data(#"{"firstLaunchDone":true,"menuBarStyle":"compact"}"#.utf8)
        let decoded = try JSONDecoder().decode(Preferences.Stored.self, from: legacyData)
        #expect(decoded.appLanguage == AppLanguageSelection.system.rawValue)

        var updated = decoded
        updated.appLanguage = AppLanguageSelection.ja.rawValue
        let roundTrip = try JSONDecoder().decode(Preferences.Stored.self, from: JSONEncoder().encode(updated))
        #expect(roundTrip.appLanguage == "ja")
    }

    @Test func scopedLanguageSynchronizesSiblingPackages() {
        for lang in HerdwayLanguage.allCases {
            HerdwayLocalization.withLanguage(lang) {
                #expect(HerdwayLocalization.current == lang)
                #expect(MCPTareLocalization.current == lang.mcpTareLanguage)
                #expect(QuotaPierLocalization.current == lang.quotaPierLanguage)
                #expect(MemoPierLocalization.current == lang.memoPierLanguage)
            }
        }
        #expect(HerdwayLocalization.current == .en)
    }

    @Test func compiledAppBundleShipsAllEightLocalizations() throws {
        let localizations = Set(Bundle.main.localizations)
        for lang in HerdwayLanguage.allCases {
            #expect(localizations.contains(lang.rawValue), "Missing bundle localization for \(lang.rawValue)")

            let lprojPath = try #require(Bundle.main.path(forResource: lang.rawValue, ofType: "lproj"))
            let lprojBundle = try #require(Bundle(path: lprojPath))

            // InfoPlist localization check
            let desktopDesc = lprojBundle.localizedString(forKey: "NSDesktopFolderUsageDescription", value: "__MISSING__", table: "InfoPlist")
            #expect(desktopDesc != "__MISSING__" && !desktopDesc.isEmpty, "Missing InfoPlist localization for \(lang.rawValue)")

            // Localizable runtime check
            let overview = HerdwayLocalization.string("Overview", language: lang)
            let systemDefault = HerdwayLocalization.string("System Default", language: lang)
            #expect(!overview.isEmpty)
            #expect(!systemDefault.isEmpty)
            if lang != .en {
                #expect(overview != "Overview", "Expected translated 'Overview' for \(lang.rawValue)")
                #expect(systemDefault != "System Default", "Expected translated 'System Default' for \(lang.rawValue)")
            } else {
                #expect(overview == "Overview")
                #expect(systemDefault == "System Default")
            }
        }
    }

    @Test func uiCopyAndFormatHelpersLocalizeAcrossLanguages() {
        // English baseline stays exact.
        #expect(Format.count(1, "session") == "1 session")
        #expect(Format.count(3, "session") == "3 sessions")
        #expect(Format.list(["A", "B", "C"]) == "A, B and C")
        #expect(SidebarSection.overview.title == "Overview")

        let now = Date(timeIntervalSince1970: 1_760_000_000)

        for lang in HerdwayLanguage.allCases where lang != .en {
            HerdwayLocalization.withLanguage(lang) {
                #expect(SidebarSection.overview.title != "Overview")
                #expect(SidebarSection.doctor.title != "Doctor")
                #expect(ScanCopy.scanning(.sessions) != "Indexing sessions…")
                #expect(WelcomeCopy.tagline != "Find sessions across coding agents.")
                #expect(LiveStateCopy.label(.waiting(reason: nil, since: nil)) != "Waiting for you")
                #expect(Format.relative(nil) != "never")
                #expect(Format.relative(now, to: now) != "just now")
                #expect(Format.shortDate(now, now: now) != "Today, " + Format.clock(now))

                let oneFinding = Format.count(1, "finding")
                let threeFindings = Format.count(3, "finding")
                #expect(oneFinding.contains("1"))
                #expect(threeFindings.contains("3"))
                #expect(threeFindings != "3 findings", "Expected localized count for \(lang.rawValue)")

                let joined = Format.list(["Claude Code", "Codex", "Antigravity"])
                #expect(joined != "Claude Code, Codex and Antigravity", "Expected localized list joiner for \(lang.rawValue)")
            }
        }
    }

    @MainActor @Test func paletteDiagnosticAndChromeStringsFollowLiveLanguageSwitches() {
        let enDestinations = PaletteCatalog.destinations.map(\.title)
        let enCommands = PaletteCatalog.commands.map(\.title)
        #expect(enDestinations.contains("Overview"))
        #expect(enCommands.contains("Open Settings"))

        let model = AppModel()
        for lang in HerdwayLanguage.allCases where lang != .en {
            HerdwayLocalization.withLanguage(lang) {
                let localizedDestinations = PaletteCatalog.destinations.map(\.title)
                let localizedCommands = PaletteCatalog.commands.map(\.title)
                #expect(localizedDestinations != enDestinations, "Palette destinations stayed English in \(lang.rawValue)")
                #expect(localizedCommands != enCommands, "Palette commands stayed English in \(lang.rawValue)")
                #expect(PaletteScope.all.title != "Everything", "PaletteScope.all stayed English in \(lang.rawValue)")
                #expect(PaletteScope.projects.title != "Projects", "PaletteScope.projects stayed English in \(lang.rawValue)")
                #expect(MCPColumn.lastCheck.title != "Last check", "MCPColumn.lastCheck stayed English in \(lang.rawValue)")
                #expect(SessionsView.DetailPane.timeline.title != "Timeline", "DetailPane.timeline stayed English in \(lang.rawValue)")
                #expect(SessionTimelinePane.InputScope.thisSession.title != "This session", "InputScope.thisSession stayed English in \(lang.rawValue)")
                #expect(model.lastRefreshDescription != "not scanned yet", "lastRefreshDescription stayed English in \(lang.rawValue)")
                let settingsRow = HelpGuide.shortcutRows.first { $0.keys == "⌘," }
                #expect(settingsRow?.action != "Settings", "HelpGuide Settings row stayed English in \(lang.rawValue)")

                // Localized scan phase labels >= 24 chars must never be truncated or glued to timing values.
                var input = DiagnosticReportInput()
                input.phases = ScanPhase.allCases.map { ($0.label, "0.12 s") }
                let report = DiagnosticReport.render(input)
                for phase in ScanPhase.allCases {
                    #expect(report.contains("  \(phase.label)  "), "Phase label '\(phase.label)' truncated or missing padding in \(lang.rawValue)")
                }
            }
        }
    }

    @MainActor @Test func greetingEmptyCopyPaletteAndMenuStringsLocalizeAcrossLanguages() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 10, day: 18, hour: 9))!
        let recent = Date(timeIntervalSince1970: 1_760_000_000)

        var inventory = Inventory()
        inventory.mcpServers = [InventoryFixture.server("linear")]
        inventory.agents = [AgentStatus(kind: .claude, homeExists: true, cliPath: "/usr/local/bin/claude",
                                        version: "2.1.0", homePath: "/fixture", dataSizeBytes: 0, lastActivity: recent)]
        var session = SessionRecord(agent: .claude, sessionId: "recent-1", projectPath: "/fixture/app",
                                    title: "Fix palette", firstPrompt: "Fix palette", startedAt: recent, endedAt: recent,
                                    models: [], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1,
                                    toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                                    commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                    contextWindow: nil, transcriptPath: "", transcriptBytes: 0, cliVersion: nil,
                                    gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        session.lastTurnStartedAt = recent
        let missingProject = PaletteItem(id: "project/missing", kind: .project, title: "Ghost", subtitle: "/missing",
                                         symbol: "folder.badge.questionmark", target: .project(path: "/missing"),
                                         recency: recent, demoted: true)

        for lang in HerdwayLanguage.allCases where lang != .en {
            HerdwayLocalization.withLanguage(lang) {
                let greeting = OverviewGreeting.title(at: morning, fullName: "Alex Rivera", calendar: calendar)
                #expect(greeting.contains("Alex") && greeting != "Good morning, Alex", "Greeting stayed English in \(lang.rawValue)")
                if lang == .ja { #expect(greeting.contains("、")) }
                if lang == .zhHans || lang == .zhHant { #expect(greeting.contains("，")) }

                let welcome = OverviewEmptyCopy.action(installed: [], hasInventory: false)
                #expect(welcome.heading != "Welcome to Herdway" && welcome.title != "See supported agents")
                let firstSession = OverviewEmptyCopy.action(installed: [.claude], hasInventory: false)
                #expect(firstSession.heading != "Ready for your first session" && firstSession.title != "See agents")
                let setup = OverviewEmptyCopy.action(installed: [.claude], hasInventory: true)
                #expect(setup.heading != "Your setup is in view" && setup.title != "Explore inventory")

                #expect(PaletteResultPreview.roleTitle(for: .project) != "Project")
                #expect(PaletteResultPreview.roleTitle(for: .server) != "MCP server")
                let preview = PalettePreviewContent(item: missingProject, sessionByID: { _ in nil })
                #expect(preview.summary != "Folder missing")

                let catalog = PaletteCatalog.build(inventory: inventory, sessions: [session])
                let leadHeading = catalog.search("").first?.heading
                #expect(leadHeading != nil && leadHeading != "Pick up where you left off")
                let serverSubtitle = catalog.items.first(where: { $0.kind == .server })?.subtitle ?? ""
                #expect(!serverSubtitle.hasSuffix("enabled"))
                let agentSubtitle = catalog.items.first(where: { $0.kind == .agent })?.subtitle ?? ""
                #expect(!agentSubtitle.hasSuffix("installed"))

                let overflow = HerdwayL10n.format("View %@ · %lld waiting for you", Format.count(2, "more live session"), 1)
                #expect(overflow.contains("2") && overflow.contains("1") && !overflow.hasPrefix("View "))
                #expect(HerdwayL10n.string("Check usage") != "Check usage")
                #expect(HerdwayL10n.string("Refresh usage") != "Refresh usage")
                #expect(HerdwayL10n.string("Quota windows") != "Quota windows")
                #expect(HerdwayL10n.string("Gathering…") != "Gathering…")
                #expect(HerdwayL10n.string("Saved") != "Saved")
                #expect(HerdwayL10n.string("Copied") != "Copied")
                #expect(InstructionColumn.readBy.title != "Read by")
                #expect(CommandColumn.command.title != "Command")
            }
        }
    }
}
