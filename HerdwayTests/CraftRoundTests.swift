import Testing
import Foundation
import SwiftUI
@testable import Herdway

// The craft round: the folder-access watcher, the ⌘K palette's reach, and the layout and typography rules the
// screens now share. Each rule that decides what a screen shows is a pure function here, so it is asserted
// without a window.

// MARK: - A folder answered during the launch scan

/// The launch scan takes about 20 s here and a person answers the folder dialogs in two or three, so the watcher
/// that clears "Waiting for macOS to grant access…" and rescans what was skipped has to be running while the
/// scan is. It used to start after the scan, find nothing outstanding and return: on 2026-09-19 the three
/// dialogs were answered 2–4 s after launch, and the sidebar still said it was waiting at `ready`.
@MainActor
@Suite struct FolderAnswerDuringScanTests {
    @Test func anAnswerClearsTheWaitAndQueuesARescanBehindTheScan() async throws {
        let model = AppModel()
        // A probe of the test's own: nothing here opens a real folder or raises a dialog.
        let probe = FolderAccessProbe()
        model.folderProbe = probe
        probe.setForTesting(.desktop, .waiting(since: Date()))
        // A scan is running. The rescan must queue behind it rather than start a second one — and, here, it
        // must not start at all, because a real scan would read this Mac's home folder.
        model.isRefreshing = true

        // What the scan does the moment its probe returns with a folder still outstanding.
        #expect(model.publishFolderAccess() != nil)
        #expect(model.folderAccessMessage?.contains("Desktop") == true)

        probe.setForTesting(.desktop, .granted(seconds: 2.4))
        for _ in 0..<40 where model.folderAccessMessage != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(model.folderAccessMessage == nil, "the waiting line outlived the answer")
        #expect(model.folderAccess[.desktop] == .granted(seconds: 2.4))
        #expect(model.pendingRefresh == .permissionGranted, "the skipped folder was never rescanned")
    }

    @Test func nothingWaitingStartsNothing() {
        let model = AppModel()
        let probe = FolderAccessProbe()
        model.folderProbe = probe
        probe.setForTesting(.desktop, .granted(seconds: 0.01))
        model.isRefreshing = true
        #expect(model.publishFolderAccess() == nil)
        #expect(model.pendingRefresh == nil)
    }
}

// MARK: - The palette

@Suite struct PaletteSearchTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func project(_ name: String, daysAgo: Double = 0) -> PaletteItem {
        PaletteItem(id: "project/\(name)", kind: .project, title: name, subtitle: "~/code/\(name)", symbol: "folder",
                    target: .project(path: "/code/\(name)"), recency: now.addingTimeInterval(-daysAgo * 86_400))
    }

    private func catalog(_ extra: [PaletteItem]) -> PaletteCatalog {
        PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands + extra)
    }

    /// With nothing typed the palette is what it was — the fourteen places — and the actions after them.
    @Test func anEmptyQueryOffersThePlacesThenTheActions() {
        let sections = catalog([project("herdway-app")]).search("   ")
        #expect(sections.map(\.kind) == [.destination, .command])
        #expect(sections[0].items.count == NavDestination.all.count)
        #expect(sections[1].items.count == PaletteCommand.allCases.count)
    }

    @Test func overviewPagesAreSearchableByName() {
        let c = catalog([])
        #expect(c.search("usage").first?.items.first?.target == .command(.usage))
        #expect(c.search("quota").first?.items.first?.target == .command(.quotas))
    }

    /// Every query finds the destinations it found before the palette learnt anything else, in the same order:
    /// the section rows still go through `NavDestination.matching`.
    @Test func destinationsAreFoundExactlyAsBefore() {
        let c = catalog([project("health-dashboard"), project("sessions-lab")])
        for query in ["health", "  LIVE   processes ", "TOKEN usage", "server performance", "hooks", "switches",
                      "commands", "sub-agents", "no-such-destination", ""] {
            let found = c.search(query).first { $0.kind == .destination }?.items.map(\.target) ?? []
            let expected = query.trimmingCharacters(in: .whitespaces).isEmpty
                ? NavDestination.all.map(PaletteItem.Target.destination)
                : NavDestination.matching(query).map(PaletteItem.Target.destination)
            #expect(found == expected, "\(query)")
        }
    }

    /// The start of a name before the middle of one, a title before a prompt that merely mentions it.
    @Test func aNameThatStartsWithTheQueryComesFirst() {
        let session = PaletteItem(id: "session/1", kind: .session, title: "Fix the scanner", subtitle: "other · Claude",
                                  symbol: "text.bubble", target: .session(id: "claude|1"), recency: now,
                                  keywords: "why does herdway skip the desktop folder")
        let sections = catalog([project("legacy-herdway"), project("herdway-app", daysAgo: 30), session]).search("herdway")
        let projects = sections.first { $0.kind == .project }?.items.map(\.title)
        #expect(projects == ["herdway-app", "legacy-herdway"])
        #expect(sections.first { $0.kind == .session }?.items.map(\.title) == ["Fix the scanner"])
    }

    /// The row highlighted when the palette opens, and opened by Return, is the best match on the page. On this
    /// Mac "herdway" first highlighted "Backups & undo" — an action whose description mentions Herdway, in a group
    /// drawn above the projects — while the project it named sat three rows down under a folder that is gone.
    @Test func theFirstRowIsTheBestMatchOnThePage() {
        let gone = PaletteItem(id: "project/Herdway", kind: .project, title: "Herdway", subtitle: "~/code/Herdway · folder missing",
                               symbol: "folder.badge.questionmark", target: .project(path: "/code/Herdway"), recency: now,
                               demoted: true)
        let session = PaletteItem(id: "session/2", kind: .session, title: "Herdway-app optimization", subtitle: "herdway-app · Claude",
                                  symbol: "text.bubble", target: .session(id: "claude|2"), recency: now)
        let sections = catalog([gone, project("herdway-app", daysAgo: 2), session]).search("herdway")
        #expect(sections.first?.kind == .project)
        #expect(sections.first?.items.map(\.title) == ["herdway-app", "Herdway"])
        #expect(!sections.contains { $0.kind == .command }, "an action matched on its description")
        // Equal best rows keep the declared order: projects before sessions.
        #expect(sections.map(\.kind) == [.project, .session])
    }

    /// Two equally good matches: the one used more recently first.
    @Test func tiesGoToTheMostRecent() {
        let rows = catalog([project("app-old", daysAgo: 9), project("app-new", daysAgo: 1)]).search("app")
        #expect(rows.first { $0.kind == .project }?.items.map(\.title) == ["app-new", "app-old"])
    }

    /// Every word has to match somewhere, and letters in order still find a half-remembered name.
    @Test func everyWordMustMatchAndLettersInOrderCount() {
        let c = catalog([project("herdway-app"), project("scanner-lab")])
        #expect(c.search("happ").first { $0.kind == .project }?.items.map(\.title) == ["herdway-app"])
        #expect(c.search("herdway lab").first { $0.kind == .project } == nil)
        #expect(PaletteCatalog.score(project("herdway-app"), words: ["herdway", "app"]) != nil)
    }

    /// A capped group says how many it held, so the cap reads as "keep typing" and not as "that is all".
    @Test func aCappedGroupKeepsItsCount() {
        let many = (0..<9).map { project("app-\($0)", daysAgo: Double($0)) }
        let section = catalog(many).search("app").first { $0.kind == .project }
        #expect(section?.items.count == PaletteItem.Kind.project.limit)
        #expect(section?.matched == 9)
        #expect(section?.items.first?.title == "app-0")
    }

    /// Actions are found by what they do as well as by their names.
    @Test func actionsAreFoundByWhatTheyDo() {
        let c = catalog([])
        #expect(c.search("rescan").first { $0.kind == .command }?.items.first?.target == .command(.refresh))
        #expect(c.search("benchmark").first { $0.kind == .command }?.items.first?.target == .command(.benchServers))
        #expect(c.search("restore").first { $0.kind == .command }?.items.first?.target == .command(.backups))
    }

    /// The catalogue built from the model carries the projects it holds and not the runs nobody started.
    @MainActor @Test func theCatalogueHoldsProjectsAndStartedSessionsOnly() {
        let model = AppModel()
        model.inventory.projects = [ProjectRecord(path: "/code/herdway-app", name: "herdway-app", exists: true, isGitRepo: true,
                                                  agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0,
                                                  localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                                                  hasProjectMCPJson: false, lastUsed: now)]
        let built = PaletteCatalog.build(from: model)
        #expect(built.items.contains { $0.target == .project(path: "/code/herdway-app") })
        #expect(built.items.filter { $0.kind == .destination }.count == NavDestination.all.count)
        #expect(!built.items.contains { $0.kind == .session })
    }
}

// MARK: - Layout rules

@Suite struct BalancedGridTests {
    private func columns(_ count: Int, fit: Int) -> Int {
        // A width that fits exactly `fit` 100 pt items with 10 pt gaps.
        BalancedGrid.columns(count: count, width: CGFloat(fit) * 110 - 10, minimumItemWidth: 100, spacing: 10)
    }

    /// Four quota windows where three fit were three and one alone; they are two and two.
    @Test func cardsSpreadOverTheRowsTheyNeed() {
        #expect(columns(4, fit: 3) == 2)
        #expect(columns(6, fit: 5) == 3)
        #expect(columns(4, fit: 4) == 4)
        #expect(columns(4, fit: 9) == 4)
        #expect(columns(5, fit: 3) == 3)
        #expect(columns(1, fit: 3) == 1)
        #expect(columns(9, fit: 4) == 3)
    }

    /// Over every count and width: as few rows as the width allows, and a last row short by less than the
    /// number of rows — the evenest split a grid can make.
    @Test func theLastRowIsAsFullAsTheCountAllows() {
        for fit in 1...8 {
            for count in 1...24 {
                let cols = columns(count, fit: fit)
                let most = min(fit, count)
                #expect(cols >= 1 && cols <= most, "count \(count) fit \(fit) → \(cols)")
                let rows = (count + cols - 1) / cols
                #expect(rows == (count + most - 1) / most, "count \(count) fit \(fit)")
                let last = count - (rows - 1) * cols
                #expect(last >= 1, "count \(count) fit \(fit)")
                #expect(cols - last < rows, "count \(count) fit \(fit): last row \(last) of \(cols)")
            }
        }
    }

    /// A width a layout proposes with no bound — an ideal-size pass — puts everything on one row.
    @Test func anUnboundedWidthIsOneRow() {
        #expect(BalancedGrid.columns(count: 5, width: .infinity, minimumItemWidth: 100, spacing: 10) == 5)
        #expect(BalancedGrid.columns(count: 0, width: 500, minimumItemWidth: 100, spacing: 10) == 1)
    }
}

// MARK: - Figures in a sentence

@Suite struct FigureEmphasisTests {
    private func figures(_ text: String) -> [String] {
        FigureEmphasis.ranges(in: text).map { String(text[$0]) }
    }

    /// The verdict's own sentences, as this Mac printed them on 2026-09-19.
    @Test func theVerdictsFiguresAreTheOnesSetApart() {
        #expect(figures("In the last Claude Code session of 57 projects the model took a median 83% of API + tool time and your own commands the rest; setup overhead (hooks, MCP start-up) was at most 10.5 s where it was measured (7 projects); 14 recorded no API time.")
                == ["57", "83%", "10.5 s", "7", "14"])
        #expect(figures("Before your first prompt Claude Code loads a median 38.8K of its 1.00M window, typically 4.2K of it yours; of the 25.42B tokens your agents spent in the last 30 days, 97.9% were cache reads — context the sessions had already sent.")
                == ["38.8K", "1.00M", "4.2K", "25.42B", "30", "97.9%"])
        #expect(figures("Claude's 7-day window, the one Claude Code marks active, is 66% spent and resets in 22h; the largest share went to herdway-app (17% of the window's tokens).")
                == ["66%", "22h", "17%"])
    }

    /// A digit inside a name or a label is not a measurement, and the comma after a number is not part of it.
    @Test func namesAndPunctuationAreLeftAlone() {
        #expect(figures("gpt-5.6-sol and DeepSeek-V4.1 on a 7-day window") == [])
        #expect(figures("was 12, and then $29,308.") == ["12", "$29,308"])
        #expect(figures("5 min, 250 ms and 2d") == ["5 min", "250 ms", "2d"])
    }

    /// Emphasis changes the weight of the figures and nothing else: the characters are the sentence's own.
    @Test func theWordsAreUnchanged() {
        let text = "Spent 60 points in 5.1 d — at that pace the window would be empty in 2d 21h."
        #expect(String(FigureEmphasis.attributed(text).characters) == text)
    }
}

// MARK: - Dates in a sorted list

@Suite struct ShortDateTests {
    private let calendar = Calendar.current

    @Test func recentDatesSayHowRecent() throws {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 19, hour: 15, minute: 30)))
        let earlierToday = try #require(calendar.date(byAdding: .hour, value: -3, to: now))
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let thisWeek = try #require(calendar.date(byAdding: .day, value: -4, to: now))
        let thisYear = try #require(calendar.date(byAdding: .day, value: -60, to: now))
        let lastYear = try #require(calendar.date(byAdding: .day, value: -400, to: now))
        #expect(Format.shortDate(earlierToday, now: now).hasPrefix("Today, "))
        #expect(Format.shortDate(yesterday, now: now).hasPrefix("Yesterday, "))
        #expect(Format.shortDate(thisWeek, now: now) == Format.weekday.string(from: thisWeek) + ", " + Format.clock(thisWeek))
        #expect(Format.shortDate(thisYear, now: now) == Format.monthDay.string(from: thisYear) + ", " + Format.clock(thisYear))
        // Before this year the time of day is dropped for the year: nobody sorts by a time from last September.
        #expect(Format.shortDate(lastYear, now: now) == Format.monthDayYear.string(from: lastYear))
        #expect(Format.shortDate(nil, now: now) == "—")
    }

    /// Never longer than the form it replaced, which is what the column was narrowed for.
    @Test func neverLongerThanTheFullForm() throws {
        let now = Date()
        for days in [0, 1, 3, 6, 30, 200, 500] {
            let d = try #require(calendar.date(byAdding: .day, value: -days, to: now))
            #expect(Format.shortDate(d, now: now).count <= Format.date(d).count, "\(days) days ago")
        }
    }
}

// MARK: - Smaller rules

@Suite struct CraftDetailTests {
    /// The Doctor's cards in drawing order: by severity first, then gathered by cause, exactly as the list drew
    /// them before the order became a function the "Start here" rule could share.
    @Test func doctorCardsKeepTheirOrder() {
        func finding(_ id: String, _ severity: FindingSeverity) -> DoctorFinding {
            DoctorFinding(id: id, severity: severity, category: .context, agent: .claude, title: id, detail: "",
                          evidence: [], paths: [], fixes: [], reclaimBytes: nil)
        }
        let rows = [finding("a", .low), finding("b", .high), finding("c", .medium), finding("d", .high), finding("e", .info)]
        let order = DoctorView.cards(rows).flatMap(\.findings).map(\.id)
        #expect(order == ["b", "d", "c", "a", "e"])
        #expect(Set(order).count == rows.count)
    }

    /// A compaction starts a new stretch of line rather than drawing a fall.
    @Test func sparklineRunsBreakAtCompactions() {
        #expect(ContextSparkline.runs(count: 5, breaks: [3]) == [0, 0, 0, 1, 1])
        #expect(ContextSparkline.runs(count: 3, breaks: []) == [0, 0, 0])
        #expect(ContextSparkline.runs(count: 4, breaks: [1, 2]) == [0, 1, 2, 2])
        #expect(ContextSparkline.runs(count: 0, breaks: [0]).isEmpty)
        #expect(ContextSparkline.isolatedIndices(count: 4, breaks: [1, 2]) == [0, 1])
        #expect(ContextSparkline.isolatedIndices(count: 2, breaks: [1]) == [0, 1])
        #expect(ContextSparkline.isolatedIndices(count: 3, breaks: []).isEmpty)
    }

    /// The step ring counts what has answered — landed or skipped — and nothing still running.
    @Test func theScanRingCountsWhatHasAnswered() {
        var phases: [ScanPhase: PhaseProgress] = [:]
        phases[.quota] = PhaseProgress(state: .done(0.1))
        phases[.permissions] = PhaseProgress(state: .skipped("waiting"))
        phases[.sessions] = PhaseProgress(state: .running)
        phases[.inventory] = PhaseProgress(state: .pending)
        #expect(ScanProgressRing.landed(phases) == 2)
    }

    /// The monogram stack names each agent once, in the order every surface draws them.
    @Test func agentStackOrderIsStable() {
        #expect(AgentStack.ordered([.opencode, .claude, .codex, .claude]) == [.claude, .codex, .opencode])
        #expect(AgentStack.ordered([]).isEmpty)
    }

    /// Every tone the screens use is in the asset catalogue: a missing colour set renders as clear, silently.
    @Test func everyToneIsInTheCatalogue() {
        for name in ["ToneCaution", "ToneCritical", "ToneInfo", "TonePositive", "ToneViolet"] {
            #expect(NSColor(named: name) != nil, "\(name) is missing from Assets.xcassets")
        }
    }
}

// MARK: - The new surfaces lay out, and render for review

/// The notice and the palette with results in it, laid out at the sizes they appear at and, with
/// `HERDWAY_UI_REVIEW_DIR` set, written out as PNGs beside the other surfaces `WorkspaceLayoutTests` renders.
@Suite(.serialized)
@MainActor
struct CraftSurfaceLayoutTests {
    @Test func theNoticeAndThePaletteFitTheirFrames() throws {
        let model = AppModel()
        model.actionNotice = "Disable docs for Codex complete"
        for scheme in [ColorScheme.light, .dark] {
            try render(ToastBanner().environmentObject(model).preferredColorScheme(scheme),
                       size: NSSize(width: 760, height: 140), name: "toast-\(scheme)")
        }
        model.actionNotice = nil
        model.lastError = "Disable docs for Codex failed: config.toml changed after the preview"
        try render(ToastBanner().environmentObject(model), size: NSSize(width: 760, height: 140), name: "toast-error")

        let now = Date()
        let items = PaletteCatalog.destinations + PaletteCatalog.commands + [
            PaletteItem(id: "project/a", kind: .project, title: "herdway-app", subtitle: "~/code/herdway-app",
                        symbol: "folder", target: .project(path: "/code/herdway-app"), recency: now),
            PaletteItem(id: "session/a", kind: .session, title: "Herdway-app optimization", subtitle: "herdway-app · Claude · 32m ago",
                        symbol: "text.bubble", agent: .claude, target: .session(id: "claude|a"), recency: now),
            PaletteItem(id: "skill/a", kind: .skill, title: "herdway-release", subtitle: "Cut a release of Herdway",
                        symbol: "sparkles", agent: .codex, target: .skill(id: "a"), recency: now),
        ]
        for scheme in [ColorScheme.light, .dark] {
            try render(QuickNavigationView(catalog: PaletteCatalog(items: items), initialQuery: "herdway", navigate: { _ in })
                        .preferredColorScheme(scheme),
                       size: NSSize(width: 700, height: 600), name: "palette-search-\(scheme)")
        }
    }

    private func render<V: View>(_ root: V, size: NSSize, name: String) throws {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        #expect(host.frame.width.isFinite && host.frame.height.isFinite)
        #expect(abs(host.frame.width - size.width) < 1, "\(name) did not fit its width")
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
        }
    }
}
