import Testing
import Foundation
import SwiftUI
@testable import Herdway

// Round 9, everything besides the degraded read (`DegradedReadTests.swift`): the login shell that ran before the
// welcome that exists to explain it, the version probe that made folders in a stranger's home, a finished phase
// that reported its progress line, a quota card that contradicted itself, and a badge nobody could read.

// MARK: - T43 · Nothing that can raise a folder dialog runs before the welcome

@Suite(.sandboxedWrites) struct LoginEnvironmentHoldTests {
    /// The hold is the whole of Q20's fix: `$SHELL -l -i` runs the person's own rc files, and an rc file that
    /// reads from `~/Documents` makes macOS ask for that folder before the welcome is on screen.
    ///
    /// Held, nothing spawns a shell, and the lookups still answer.
    ///
    /// Counted, not timed. The first version of this test measured how long `locations` took and accepted
    /// anything under half a second — which the singleton's own cache satisfies whether or not the hold does
    /// anything, so a mutation that removed the hold entirely survived it. `shellSpawnCount` exists for this.
    @Test func aHeldLookupAnswersWithoutSpawningAShell() async throws {
        // A fresh instance, so the hold is the only thing that can stop the spawn — see `makeForTesting`.
        let env = LoginEnvironment.makeForTesting()
        env.hold()
        #expect(env.isHeld)

        let locations = env.locations
        let environment = env.environment
        env.warm()
        try await Task.sleep(for: .milliseconds(200))
        #expect(env.shellSpawnCount == 0, "a held lookup started the login shell")

        #expect(!locations.path.isEmpty, "held or not, a lookup has to answer with a usable PATH")
        // The common tool directories are appended either way, so `which` behaves the same while held.
        #expect(locations.path.contains("/usr/bin"))
        #expect(environment["PATH"]?.contains("/usr/bin") == true)
        // And nothing a held lookup produced was kept: the first real resolution is the one that lasts.
        #expect(env.release().path == locations.path)
    }

    /// What a held lookup gives back is never written to the snapshot or kept: the first real resolution after
    /// the welcome is the one that lasts. Otherwise a first launch would pin the GUI's minimal PATH — no
    /// Homebrew, no nvm — and report every agent as uninstalled for as long as the rc files went unchanged.
    @Test func aHeldAnswerIsNotKept() {
        let env = LoginEnvironment.makeForTesting()
        env.hold()
        let during = env.locations
        let after = env.release()
        #expect(after.path == during.path, "release reports the locations that were in force while held")
        #expect(!env.isHeld)
    }

    /// The PATH `release()` reports, on the launch the hold exists for: nothing cached and no snapshot.
    ///
    /// The two tests above compare `release()` with a held `locations`, and both pass whenever a snapshot has
    /// already been read — `locations` caches it and `release()` hands the same object back. That is the
    /// branch a full suite run happens to take, because another suite resolves the login environment into the
    /// shared cache first. The branch nobody covered rebuilt the locations from the raw process environment
    /// while the held lookups had been appending the common tool directories, so the caller was told a PATH
    /// that had never been in force. A fresh instance reads no snapshot, so this pins that branch directly.
    @Test func releaseReportsTheHeldPathWhenNothingWasCached() throws {
        let env = LoginEnvironment.makeForTesting()
        env.hold()
        let after = env.release()
        let held = try #require(LoginEnvironment.withCommonToolPaths(ProcessInfo.processInfo.environment)["PATH"])
        #expect(after.path == held, "release reported a PATH the held lookups never answered with")
        #expect(after.path.contains("/usr/bin"))
    }

    @Test func commonToolPathsAreAppendedOnceAndKeepTheirOrder() {
        let base = LoginEnvironment.withCommonToolPaths(["PATH": "/opt/homebrew/bin:/custom"])
        let parts = (base["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(parts.prefix(2) == ["/opt/homebrew/bin", "/custom"], "the shell's own order is preserved")
        #expect(parts.filter { $0 == "/opt/homebrew/bin" }.count == 1, "an entry already on PATH is not added again")
        #expect(parts.contains("/usr/bin") && parts.contains("/bin"))
    }
}

@MainActor
@Suite(.sandboxedWrites) struct WelcomeReleasesTheShellTests {
    private func isolated() -> (AppModel, UserDefaults, String) {
        let suite = TestSandbox.defaultsDomain()
        let defaults = TestDefaults.make(domain: suite)
        return (AppModel(preferences: Preferences(defaults: defaults)), defaults, suite)
    }

    /// Answering the welcome lets the shell run again. Closing it without answering does too — the sheet is
    /// gone either way, and holding past it would leave the rest of the launch on a PATH with no Homebrew in
    /// it, which reports every agent as uninstalled.
    @Test func bothWaysOutOfTheWelcomeReleaseTheShell() async throws {
        for answered in [true, false] {
            let (model, defaults, suite) = isolated()
            defer { defaults.removePersistentDomain(forName: suite) }
            LoginEnvironment.shared.hold()
            #expect(LoginEnvironment.shared.isHeld)
            if answered { model.finishWelcome(autoBench: false) } else { model.welcomeClosedWithoutAnswer() }
            #expect(!LoginEnvironment.shared.isHeld, "the shell stayed held after the welcome went away (answered: \(answered))")
        }
    }

    /// A quit is the one exception: `quit()` stops the scan before the folder probe, and a shell spawned on the
    /// way out is a dialog raised as the app goes away.
    @Test func aQuitFromTheWelcomeDoesNotStartTheShell() async throws {
        let (model, defaults, suite) = isolated()
        defer { defaults.removePersistentDomain(forName: suite) }
        model.terminate = {}
        model.showWelcome = true
        LoginEnvironment.shared.hold()
        defer { LoginEnvironment.shared.release() }
        model.quit()
        #expect(LoginEnvironment.shared.isHeld, "quitting from the welcome released the login shell")
    }
}

// MARK: - T44 · The version probe makes no folder in anyone's home

@Suite struct VersionProbeHomeTests {
    /// Measured on an empty synthetic home, 2026-09-20: `codex --version` created `~/.codex`,
    /// `gemini --version` created `~/.gemini`, `copilot --version` created `~/Library`. All four installed CLIs
    /// print the identical version string under a throwaway `HOME`, so the probe gets one of Herdway's own.
    @Test func everyAgentGetsItsOwnThrowawayHomeInsideHerdwaysCaches() {
        defer { InventoryScanner.clearProbeHomes() }
        var seen: Set<String> = []
        for agent in AgentKind.allCases {
            let home = InventoryScanner.probeHome(for: agent)
            #expect(FS.isDirectory(home), "\(agent.rawValue) got no probe home")
            #expect(home.path.hasPrefix(FS.cachesDirectory.path), "\(agent.rawValue)'s probe home is outside Herdway's caches: \(home.path)")
            #expect(home.path != FS.home.path, "the probe home is the person's home")
            #expect(seen.insert(home.path).inserted, "two agents share one probe home, and the probes run concurrently")
        }
    }

    /// Emptied on the way in, so a CLI that reads a config from its home sees the same absence every time and
    /// the version it prints is not a function of the last probe.
    @Test func aProbeHomeStartsEmptyEveryTime() throws {
        defer { InventoryScanner.clearProbeHomes() }
        let first = InventoryScanner.probeHome(for: .codex)
        try Data("left over".utf8).write(to: first.appending(path: "stale.json"))
        let second = InventoryScanner.probeHome(for: .codex)
        #expect(second == first)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: second.path))?.isEmpty == true)
    }

    /// And nothing outlives the answer it was made for.
    @Test func theProbeHomesAreClearedAfterwards() {
        _ = InventoryScanner.probeHome(for: .antigravity)
        InventoryScanner.clearProbeHomes()
        #expect(!FS.isDirectory(FS.cachesDirectory.appending(path: "VersionProbeHome")))
    }
}

// MARK: - T45 · A finished phase reports what it found

@Suite struct PhaseResultTests {
    /// `phase(_:_:_:)` keeps the previous detail when given an empty one, so a `.done` with no detail left the
    /// progress line standing as the phase's answer: the ready file said `phase usage 0.689 "Computing usage…"`
    /// and `phase forecast 0.255 "Forecasting context…"` — which is what a tester's diagnostic report carried
    /// when a number looked wrong, and what Settings ▸ Diagnostics showed beside them.
    ///
    /// Held to the rule rather than to a scan: a scan here would read this Mac's own folders and wait on a
    /// consent dialog nobody is there to answer. The other half of the guard is the type system — `run` now
    /// takes its result closure as a required parameter, so a phase cannot be added back without one.
    @Test func aFinishedPhaseNamesWhatItFoundAndNotWhatItWasDoing() {
        let details = [AppModel.usageDetail(projects: 445, skills: 12, servers: 9),
                       AppModel.forecastDetail(1_284),
                       AppModel.settingsDetail(switches: 13, timed: 74)]
        for detail in details {
            #expect(!detail.isEmpty)
            #expect(!detail.hasSuffix("…"), "a finished phase is reporting its progress line: \(detail)")
            #expect(detail.rangeOfCharacter(from: .decimalDigits) != nil, "a result with no number in it: \(detail)")
        }
        // And none of them is one of the running labels the same phases show.
        let running = Set(ScanPhase.allCases.map { $0.label } + ["Computing usage", "Forecasting context", "Reading switches and latency"])
        for detail in details { #expect(!running.contains(detail)) }
    }

    /// The counts land in the sentence, so a phase that found nothing says so rather than printing a stale one.
    @Test func theResultsCarryTheCountsTheyWereGiven() {
        #expect(AppModel.usageDetail(projects: 0, skills: 0, servers: 0).hasPrefix("0 projects"))
        // One of a thing is not "1 servers". The ready file printed exactly that before this was a function.
        #expect(AppModel.usageDetail(projects: 1, skills: 1, servers: 1) == "1 project · 1 skill and 1 server with recorded use")
        #expect(AppModel.forecastDetail(1_284).contains("1,284"))
        #expect(AppModel.settingsDetail(switches: 13, timed: 74).contains("13 switches"))
    }
}

// MARK: - T46 · Readings drawn as readings

@Suite struct QuotaTrendPresentationTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(used: Double, resetIn: TimeInterval = 3 * 86400) -> QuotaWindow {
        QuotaWindow(agent: .codex, label: "Weekly", usedPercent: used, resetsAt: now.addingTimeInterval(resetIn),
                    windowSeconds: 604_800, fetchedAt: now, plan: nil, source: "~/fixture", note: nil, key: "Weekly")
    }

    private func samples(_ points: [(ago: TimeInterval, used: Double)]) -> [QuotaSample] {
        points.map { QuotaSample(window: "codex|Weekly", at: now.addingTimeInterval(-$0.ago), usedPercent: $0.used,
                                 resetsAt: now.addingTimeInterval(3 * 86400)) }
    }

    /// A stale reading no longer contradicts the card above it. Measured on this Mac: a card reading "41%
    /// remaining capacity" over "Spent 59 points in 17.6 h — at that pace the window would already be empty",
    /// because the newest reading was 1d 3h old.
    @Test func aStaleReadingNamesItsAgeInsteadOfAssertingEmptiness() throws {
        // 59 points over 17.6 h, last read 27 h ago: the arithmetic empties the window ~12 h after that
        // reading, which is 15 h before now.
        let run = samples([(ago: 27 * 3600 + 17.6 * 3600, used: 0), (ago: 27 * 3600, used: 59)])
        let text = try #require(QuotaTrend.pace(in: run, window: window(used: 59), now: now))
        #expect(!text.contains("would already be empty"), "the sentence still asserts emptiness: \(text)")
        #expect(text.contains("newest reading is"), "the sentence does not name the staleness: \(text)")
        #expect(text.contains("Codex"), "the sentence does not say whose figure the card is showing: \(text)")
        #expect(text.contains("59 points"), "the measured spend was dropped: \(text)")
    }

    /// With a fresh reading the old sentence is the right one, and it is kept.
    @Test func aFreshReadingStillSaysTheWindowWouldAlreadyBeEmpty() throws {
        let run = samples([(ago: 6 * 3600, used: 2), (ago: 60, used: 99.8)])
        let text = try #require(QuotaTrend.pace(in: run, window: window(used: 99.8), now: now))
        #expect(text.contains("would already be empty"), "a fresh, exhausting pace should say so: \(text)")
    }

    /// A run too narrow to be seen as a line is drawn as the reading it is. Three two-sample runs a minute
    /// long, inside a seven-day window, were three 1.5 pt strokes spanning a fraction of a pixel each — which
    /// is what made the Overview's quota cards read as broken rather than as bursty.
    @Test func shortRunsAreDrawnAsPointsAndLongOnesAsLines() {
        let domain = now.addingTimeInterval(-7 * 86400)...now
        let narrow = [samples([(ago: 6 * 86400, used: 4), (ago: 6 * 86400 - 60, used: 5)]),
                      samples([(ago: 5 * 86400, used: 9), (ago: 5 * 86400 - 30, used: 10)])]
        let wide = [samples([(ago: 3 * 86400, used: 20), (ago: 1 * 86400, used: 48)])]
        let split = RunwayChart.marks(segments: narrow + wide, domain: domain)
        #expect(split.lines.count == 1, "a run spanning two days is a line")
        #expect(split.dots.count == 2, "two runs of a minute inside a week are dots")
        // The dot is a real sample at its real time and height — nothing averaged.
        #expect(split.dots.map(\.usedPercent).sorted() == [5, 10])
    }

    @Test func aRunOfOneSampleIsAlwaysADot() {
        let domain = now.addingTimeInterval(-86400)...now
        let split = RunwayChart.marks(segments: [samples([(ago: 3600, used: 12)])], domain: domain)
        #expect(split.lines.isEmpty && split.dots.count == 1)
    }

    @Test func quotaChartIncludesReadingsAboveOneHundredPercent() {
        let trend = QuotaTrend(segments: [samples([(ago: 3600, used: 98), (ago: 0, used: 112)])])
        #expect(trend.chartYMaximum == 112)
        #expect(QuotaTrend(segments: [samples([(ago: 3600, used: 20), (ago: 0, used: 80)])]).chartYMaximum == 100)
    }

    /// The space between runs is time in which the agent wrote no sample, and the caption says so — otherwise
    /// "the chart is broken" is the likelier reading of the gaps.
    @Test func theCaptionSaysHowManyRunsAreDrawn() {
        #expect(QuotaTrend.runsClause(1).isEmpty, "one run needs no explanation")
        #expect(QuotaTrend.runsClause(4).contains("4 separate runs"))
        #expect(QuotaTrend.runsClause(4).contains("nothing between them"))
    }
}

// MARK: - T47 · One number, one meaning

@MainActor
@Suite(.sandboxedWrites) struct SidebarBadgeTests {
    /// The sidebar said 9 and the Doctor's page said 64 of 64, with nothing on either surface saying what
    /// either number counted. They come from one function now, and the header prints what it counts. Since
    /// EXPERIENCE_PLAN T69 that number is "need you": unreviewed high-priority findings only.
    @Test func theDoctorBadgeAndItsHeaderCountTheSameThing() {
        let suite = TestSandbox.defaultsDomain()
        let defaults = TestDefaults.make(domain: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(preferences: Preferences(defaults: defaults))
        func finding(_ id: String, _ severity: FindingSeverity) -> DoctorFinding {
            DoctorFinding(id: id, severity: severity, category: .hygiene, agent: nil, title: id, detail: "",
                          evidence: [], paths: [], fixes: [])
        }
        model.findings = [finding("a", .high), finding("b", .medium), finding("c", .low), finding("d", .info)]
        #expect(model.needsYouCount == 1)
        #expect(model.sidebarBadge(for: .doctor) == model.needsYouCount)
        #expect(SidebarView.badgeMeaning(.doctor, count: model.needsYouCount) == "1 finding needs you: high priority, not yet reviewed")
        #expect(model.findingSummary == "1 needs you · 2 when you have time · 1 for awareness")
    }

    /// Every badged row says what its number is. A bare figure is a guess the reader has to make.
    @Test func everyBadgedSectionExplainsItsNumber() {
        let suite = TestSandbox.defaultsDomain()
        let defaults = TestDefaults.make(domain: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(preferences: Preferences(defaults: defaults))
        for section in SidebarSection.allCases {
            let badged = model.sidebarBadge(for: section) != nil
            let meaning = SidebarView.badgeMeaning(section, count: 3)
            #expect(badged == !meaning.isEmpty,
                    "\(section.rawValue): badge \(badged ? "shown" : "absent") but meaning \(meaning.isEmpty ? "absent" : "shown")")
        }
    }
}
