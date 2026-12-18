import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// T80 · Personality pass (EXPERIENCE_PLAN §5.7): editorial artwork follows workspace state, a window that has just
// started again says so once, and illustrations never stand beside an error, a refusal or a destructive confirmation.

@Suite struct HerdwayPersonalityTests {
    @Test func theArtworkAndPulseFollowWorkspaceState() {
        #expect(WorkspacePulseCard.artwork(scanning: true, attention: nil) == .inspect)
        #expect(WorkspacePulseCard.artwork(scanning: true, attention: 0) == .inspect)
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 2) == .inspect)
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 0) == .welcome)
        // Before the Doctor has landed nothing is counted, so calm welcome artwork applies.
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: nil) == .welcome)
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 2, live: nil) == "2 things need you.")
        // Suppress redundant self-links in the sidebar when already viewing Doctor or Live Runtime.
        #expect(WorkspacePulseCard.isActionable(scanning: false, waiting: 0, whatsNew: false, needYou: 2, currentSection: .overview))
        #expect(!WorkspacePulseCard.isActionable(scanning: false, waiting: 0, whatsNew: false, needYou: 2, currentSection: .doctor))
        #expect(WorkspacePulseCard.isActionable(scanning: false, waiting: 1, whatsNew: false, needYou: 0, currentSection: .overview))
        #expect(!WorkspacePulseCard.isActionable(scanning: false, waiting: 1, whatsNew: false, needYou: 0, currentSection: .runtime))
        #expect(!WorkspacePulseCard.isActionable(scanning: false, waiting: 0, whatsNew: false, needYou: 0, currentSection: .overview))
    }

    /// Editorial artwork appears only in welcomes, quiet states and completions — never on surfaces that show
    /// an error, a refusal or a destructive confirmation (plan §4, principle 6).
    @Test func noIllustrationOnErrorOrDestructiveSurfaces() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Herdway")
        let artworkTokens = [
            "HerdwayIllustration(", "artwork:", "Image(\"HerdwayIllus", "mascot:",
        ]
        // Every surface that presents `lastError`, a preview notice, a destructive role or a confirmation dialog.
        let grave: [(file: String, view: String?)] = [
            ("UI/Components/ChangePreviewSheet.swift", nil), ("UI/Components/Toast.swift", nil),
            ("UI/Sections/BackupsView.swift", nil), ("UI/Components/DiagnosticReportView.swift", nil),
            ("UI/Components/Components.swift", "struct FixOutcomeStrip"),
            ("UI/Components/Components.swift", "struct StartupFollowUpLine"),
        ]
        for (file, view) in grave {
            let text = try String(contentsOf: root.appending(path: file), encoding: .utf8)
            let body = try view.map { name -> String in
                let start = try #require(text.range(of: name), "\(name) is gone from \(file)")
                let rest = text[start.upperBound...]
                let end = ["\nstruct ", "\n// MARK: -", "\nextension "].compactMap { rest.range(of: $0)?.lowerBound }.min() ?? rest.endIndex
                return String(rest[..<end])
            } ?? text
            for token in artworkTokens { #expect(!body.contains(token), "\(token) in \(view ?? file)") }
        }
        // Editorial artwork lives only in calm, allowed files.
        let allowed: Set<String> = ["HerdwaySuite.swift", "DoctorView.swift", "OverviewRightNow.swift", "Components.swift",
                                    "AgentOrbit.swift", "WelcomeSheet.swift", "ContentView.swift", "ProjectsView.swift",
                                    "CommandPalette.swift", "OverviewView.swift", "WhatsNew.swift", "ScanStatusBanner.swift"]
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        #expect(files.count > 50)
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            if artworkTokens.contains(where: text.contains) {
                #expect(allowed.contains(url.lastPathComponent), "editorial artwork in \(url.lastPathComponent)")
            }
        }
    }
}

@Suite struct QuotaRefillTests {
    private static let now = Date(timeIntervalSince1970: 1_790_000_000)
    private static func at(_ minutes: Double) -> Date { now.addingTimeInterval(minutes * 60) }

    private func window(used: Double, reset: Date, read: Date) -> QuotaWindow {
        QuotaWindow(agent: .claude, label: "5-hour", usedPercent: used, resetsAt: reset, windowSeconds: 18_000,
                    fetchedAt: read, plan: nil, source: "fixture", key: "session")
    }

    private func store(_ samples: [(minutes: Double, used: Double, reset: Date)], id: String) -> QuotaHistorySnapshot {
        var s = QuotaHistorySnapshot()
        s.series[id] = samples.map { QuotaSample(window: id, at: Self.at($0.minutes), usedPercent: $0.used, resetsAt: $0.reset) }
        return s
    }

    /// 82 % spent when the old period was last read, 3 % on the first reading of the new one, ten minutes ago.
    @Test func theFirstReadingsOfANewPeriodSayRefilled() throws {
        let oldReset = Self.at(-60), newReset = Self.at(230)
        let w = window(used: 3, reset: newReset, read: Self.at(-10))
        let s = store([(-200, 60, oldReset), (-70, 82, oldReset), (-10, 3, newReset)], id: w.id)
        let refill = try #require(s.refill(for: w, at: Self.now))
        #expect(refill.sentence == "Refilled — 97% left")
        #expect(refill.since == Self.at(-10))
        // Codex writes a reading every turn: later readings of the same period keep the moment until it lasts out.
        let later = window(used: 5, reset: newReset, read: Self.at(-1))
        let busier = store([(-70, 82, oldReset), (-10, 3, newReset), (-5, 4, newReset), (-1, 5, newReset)], id: w.id)
        #expect(busier.refill(for: later, at: Self.now)?.sentence == "Refilled — 95% left")
        #expect(busier.refill(for: later, at: Self.at(25)) == nil, "the moment lasts as long as a reading is fresh")
    }

    /// The review's cases. Two ChatGPT accounts on one plan share a window id: switching to the account whose reset is
    /// later moves `resets_at` forward with the old reset still days ahead. Nothing reset, so nothing refilled.
    @Test func anAccountSwitchIsNotARefill() {
        let id = "codex|codex|10080|plus"
        let resetB = Self.at(5 * 24 * 60), resetA = Self.at(7 * 24 * 60)
        var store = QuotaHistorySnapshot()
        store.series[id] = [QuotaSample(window: id, at: Self.at(-300), usedPercent: 25, resetsAt: resetB),
                            QuotaSample(window: id, at: Self.at(-20), usedPercent: 26, resetsAt: resetB),
                            QuotaSample(window: id, at: Self.at(-5), usedPercent: 16, resetsAt: resetA)]
        let live = QuotaWindow(agent: .codex, label: "Weekly", usedPercent: 16, resetsAt: resetA, windowSeconds: 10_080 * 60,
                               fetchedAt: Self.at(-5), plan: "plus", source: "fixture", key: "codex|10080|plus")
        #expect(live.id == id)
        #expect(store.refill(for: live, at: Self.now) == nil)
    }

    /// Claude's 5-hour window passes through `percent: 0, resets_at: null` between periods; the refill is told across it.
    @Test func claudesInBetweenReadingDoesNotHideTheRefill() {
        let id = "claude|session"
        let oldReset = Self.at(-90), newReset = Self.at(280)
        var store = QuotaHistorySnapshot()
        store.series[id] = [QuotaSample(window: id, at: Self.at(-120), usedPercent: 82, resetsAt: oldReset),
                            QuotaSample(window: id, at: Self.at(-30), usedPercent: 0, resetsAt: nil),
                            QuotaSample(window: id, at: Self.at(-10), usedPercent: 3, resetsAt: newReset)]
        let live = window(used: 3, reset: newReset, read: Self.at(-10))
        #expect(live.id == id)
        #expect(store.refill(for: live, at: Self.now)?.sentence == "Refilled — 97% left")
        // The in-between reading itself publishes no period, so it says nothing.
        let between = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 0, resetsAt: nil, windowSeconds: 18_000,
                                  fetchedAt: Self.at(-30), plan: nil, source: "fixture", key: "session")
        #expect(store.refill(for: between, at: Self.at(-29)) == nil)
    }

    /// A refill never stands in for "Running low": a new period spent fast is still spent.
    @Test func aLowWindowSaysLowNotRefilled() throws {
        let id = "codex|codex|300|plus"
        let oldReset = Self.at(-40), newReset = Self.at(270)
        var store = QuotaHistorySnapshot()
        store.series[id] = [QuotaSample(window: id, at: Self.at(-45), usedPercent: 96, resetsAt: oldReset),
                            QuotaSample(window: id, at: Self.at(-25), usedPercent: 40, resetsAt: newReset),
                            QuotaSample(window: id, at: Self.at(-1), usedPercent: 85, resetsAt: newReset)]
        let live = QuotaWindow(agent: .codex, label: "5-hour", usedPercent: 85, resetsAt: newReset, windowSeconds: 18_000,
                               fetchedAt: Self.at(-1), plan: "plus", source: "fixture", key: "codex|300|plus")
        let reading = QuotaReading(window: live, now: Self.now)
        let runway = QuotaRunway(reading)
        #expect(runway.paceLine == "Running low")
        #expect(store.shownRefill(for: reading, runway: runway) == nil)
    }

    /// A window that has sat full for weeks is not news the next time it is read.
    @Test func aLongIdleWindowIsNotAnnouncedAsRefilled() {
        let id = "claude|session"
        var store = QuotaHistorySnapshot()
        store.series[id] = [QuotaSample(window: id, at: Self.at(-20 * 24 * 60), usedPercent: 80, resetsAt: Self.at(-20 * 24 * 60 + 60)),
                            QuotaSample(window: id, at: Self.at(-10), usedPercent: 3, resetsAt: Self.at(230))]
        #expect(store.refill(for: window(used: 3, reset: Self.at(230), read: Self.at(-10)), at: Self.now) == nil)
    }

    @Test func onlyAReadingThatShowsTheRefillCounts() {
        let oldReset = Self.at(-60), newReset = Self.at(230)
        let w = window(used: 0, reset: newReset, read: Self.at(-10))
        // The first reading Herdway ever kept is not a refill.
        #expect(store([(-10, 0, newReset)], id: w.id).refill(for: w, at: Self.now) == nil)
        // A window at 2 % coming back at 0 % was never low enough for "refilled" to mean anything.
        #expect(store([(-70, 2, oldReset), (-10, 0, newReset)], id: w.id).refill(for: w, at: Self.now) == nil)
        // A reset that moves back is another account's counter under the same id, not a new period.
        let back = window(used: 0, reset: Self.at(-600), read: Self.at(-10))
        #expect(store([(-70, 82, oldReset), (-10, 0, Self.at(-600))], id: w.id).refill(for: back, at: Self.now) == nil)
        // The live reading must be the new period's.
        let stale = window(used: 82, reset: oldReset, read: Self.at(-70))
        #expect(store([(-70, 82, oldReset), (-10, 0, newReset)], id: w.id).refill(for: stale, at: Self.now) == nil)
        // A window that publishes no reset time has no period to start again.
        var none = QuotaHistorySnapshot()
        none.series[w.id] = [QuotaSample(window: w.id, at: Self.at(-70), usedPercent: 80, resetsAt: nil),
                             QuotaSample(window: w.id, at: Self.at(-10), usedPercent: 0, resetsAt: nil)]
        #expect(none.refill(for: QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 0, resetsAt: nil, windowSeconds: 18_000,
                                             fetchedAt: Self.at(-10), plan: nil, source: "fixture", key: "session"), at: Self.now) == nil)
    }
}

/// The sidebar workspace pulse card in busy and quiet states across both appearances.
@MainActor
@Suite struct PersonalityRenderTests {
    @Test func theWorkspacePulseInBothMoods() throws {
        let busy = designModel()
        let quiet = designModel()
        quiet.findings = []
        #expect(busy.needsYouCount > 0 && quiet.needsYouCount == 0)
        for (model, name) in [(busy, "attention"), (quiet, "quiet")] {
            for scheme in [ColorScheme.light, .dark] {
                try renderForReview(WorkspacePulseCard(alwaysShow: true).environmentObject(model).frame(width: 220).padding(12)
                                        .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 244, height: 110),
                                    name: "t80-pulse-\(name)-\(scheme == .dark ? "dark" : "light")")
            }
        }
    }
}
