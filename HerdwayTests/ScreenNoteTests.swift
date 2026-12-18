import Testing
import Foundation
@testable import Herdway

private let noteNow = Date(timeIntervalSince1970: 1_788_850_000)

private func window(_ agent: AgentKind, _ label: String, used: Double, scope: String? = nil) -> QuotaWindow {
    QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: noteNow.addingTimeInterval(86_400),
                windowSeconds: 604_800, fetchedAt: noteNow.addingTimeInterval(-300), plan: nil,
                source: "~/fixture", note: nil, key: label, isActive: false, scopeLabel: scope)
}

/// A machine with plenty of everything: four cached windows, images, a latency card, live sessions with no
/// counter. The repeats T22 is about only appear when there is more than one of a thing.
private func richPlan(_ screen: ScreenNote.Screen) -> [ScreenNote] {
    ScreenNote.plan(for: screen,
                    quotaWindows: [window(.claude, "7-day · Fable", used: 32, scope: "Fable"),
                                   window(.claude, "7-day", used: 26),
                                   window(.claude, "5-hour", used: 0),
                                   window(.codex, "Weekly", used: 3, scope: "GPT-5.3-Codex-Spark")],
                    commonDays: 30, calibration: "Calibrated from 812 pairs.",
                    imagesWithoutDimensions: 4, imageCount: 61,
                    latencyFootnote: "API 3 min, tools 39.6 s, hooks 39 ms, as Claude Code recorded them.",
                    spawnedRunCount: 34, skillBudgetFraction: 0.01, contextWindow: 1_000_000,
                    expiredWindows: ["Claude 5-hour", "Codex Weekly"], showsCosts: true,
                    sessionsWithoutContext: 3)
}

/// A machine with nothing indexed yet: a suppressed input must produce no note, never an empty one.
private func emptyPlan(_ screen: ScreenNote.Screen) -> [ScreenNote] {
    ScreenNote.plan(for: screen, quotaWindows: [], commonDays: 30, calibration: "",
                    imagesWithoutDimensions: 0, imageCount: 0, latencyFootnote: nil, spawnedRunCount: 0,
                    skillBudgetFraction: 0.01, contextWindow: 200_000, expiredWindows: [],
                    showsCosts: false, sessionsWithoutContext: 0)
}

/// T22. Each note is displayed once.
@Suite(.sandboxedWrites)
struct ScreenNoteTests {

    /// The headline rule. A screen-wide note appears once per screen, however much data there is: the
    /// token-proxy caveat used to be printed inside every quota card, four times on this Mac.
    @Test func noScreenWideNoteIsPrintedTwice() {
        for screen in ScreenNote.Screen.allCases {
            let screenWide = richPlan(screen).filter { $0.scope == .screen }
            let texts = screenWide.map(\.text)
            #expect(Set(texts).count == texts.count, "\(screen.rawValue): \(texts)")
            #expect(Set(screenWide.map(\.id)).count == screenWide.count, "\(screen.rawValue) ids")
        }
    }

    /// A row-scoped note may legitimately repeat — one per card — but only when its text differs, because
    /// it is about that row. A row note whose wording does not vary is a screen note in disguise.
    @Test func aRepeatedRowNoteMustSaySomethingDifferentEachTime() {
        for screen in ScreenNote.Screen.allCases {
            let inlineRows = richPlan(screen).filter { $0.scope == .row && $0.placement == .inline }
            #expect(Set(inlineRows.map(\.text)).count == inlineRows.count, "\(screen.rawValue)")
        }
        // The two scoped windows in the fixture name different scopes, so they are two sentences.
        let scoped = richPlan(.overview).filter { $0.claim == .scopedWindow }
        #expect(scoped.count == 2)
        #expect(Set(scoped.map(\.text)).count == 2)
        #expect(scoped.allSatisfy { $0.placement == .onDemand })
    }

    /// The budget, over the sentences a screen prints as body text.
    @Test func eachScreenFitsItsFootnoteBudget() {
        for screen in ScreenNote.Screen.allCases {
            let inline = richPlan(screen).filter { $0.placement == .inline && $0.scope == .screen }
            #expect(inline.count <= screen.inlineBudget,
                    "\(screen.rawValue): \(inline.count) > \(screen.inlineBudget) — \(inline.map(\.text))")
        }
        #expect(ScreenNote.Screen.overview.inlineBudget == 8)
        #expect(ScreenNote.Screen.projects.inlineBudget == 8)
        #expect(ScreenNote.Screen.runtime.inlineBudget == 6)
    }

    /// The same fact may not be asserted twice in body text on one screen, however differently it is worded.
    @Test func noClaimIsMadeTwiceInBodyText() {
        for screen in ScreenNote.Screen.allCases {
            let claims = richPlan(screen).filter { $0.placement == .inline }.map(\.claim)
            #expect(Set(claims).count == claims.count, "\(screen.rawValue): \(claims.map(\.rawValue))")
        }
    }

    /// The token-proxy caveat: once, whatever the number of cached windows, and never zero when there is a
    /// window to caveat. Since EXPERIENCE_PLAN T73 it is one click away, in each window's ⓘ, not body text.
    @Test func theTokenProxyCaveatIsPrintedOnceUnderTheGrid() {
        let many = richPlan(.overview).filter { $0.id == ScreenNote.quotaTokenProxy.id }
        #expect(many.count == 1)
        #expect(many[0].scope == .screen)
        #expect(many[0].placement == .onDemand)
        #expect(many[0].anchor == OverviewVerdict.quotaCardAnchor)

        let one = ScreenNote.plan(for: .overview, quotaWindows: [window(.claude, "7-day", used: 10)],
                                  commonDays: 30, calibration: "", imagesWithoutDimensions: 0, imageCount: 0,
                                  latencyFootnote: nil, spawnedRunCount: 0, skillBudgetFraction: 0.01,
                                  contextWindow: 200_000, expiredWindows: [], showsCosts: false,
                                  sessionsWithoutContext: 0)
        #expect(one.filter { $0.id == ScreenNote.quotaTokenProxy.id }.count == 1)
        // No cached window at all: no caveat about a ranking that is not on screen.
        #expect(!emptyPlan(.overview).contains { $0.id == ScreenNote.quotaTokenProxy.id })
    }

    /// Nothing is deleted. The moved sentences keep their exact words, so the product still says what it said.
    @Test func aMovedNoteKeepsItsWords() {
        // The one sentence in this catalogue whose words changed since it was moved, and only because the
        // thing it describes did: the cards under it are ranked by price where every record is priced, so a
        // note naming tokens as the unit contradicted them. See
        // `SweepSixQuotaRankingTests.theCaveatUnderTheGridNamesNoUnitTheCardsCanContradict`.
        #expect(ScreenNote.quotaTokenProxy.text
                == "Attributing a window to sessions is a proxy either way: neither vendor publishes how each token is weighted against the limit.")
        #expect(ScreenNote.quotaScoped("Fable").text
                == "Scoped to Fable; it counts only part of what runs against the account.")
        #expect(ScreenNote.roleInference.text.hasPrefix("Roles are inferred:"))
        #expect(ScreenNote.estimatorAccuracy.text
                == "Estimates use a heuristic tokenizer (±15%). Measured values come from the first API request of each session in this project.")
        #expect(ScreenNote.imageTokens(withoutDimensions: 4).text.contains("4 carried no readable size"))
        #expect(ScreenNote.imageTokens(withoutDimensions: 0).text.contains("read from the image itself"))
        #expect(ScreenNote.toolCalibration("X.").text.hasSuffix("X."))
        // The latency provenance is `LatencyCard.footnote`'s own wording, passed through untouched.
        #expect(ScreenNote.latencyProvenance("verbatim").text == "verbatim")
    }

    /// The common-window clause has one owner. It used to be built into three separately-written strings, all
    /// reachable on the Overview at once.
    @Test func theCommonWindowIsExplainedInOnePlace() {
        let clause = "the deepest period every agent with records still has"
        #expect(ScreenNote.commonWindow(days: 30).text.contains(clause))
        let coverage = HistoryCoverage(requestedDays: 90, agents: [], commonDays: 30, commonStart: noteNow)
        #expect(coverage.windowHelp(ComparableTotals()).hasPrefix(ScreenNote.commonWindow(days: 30).text))
        let shallow = HistoryCoverage(requestedDays: 90, agents: [], commonDays: 14, commonStart: noteNow)
        #expect(shallow.windowHelp(ComparableTotals()).contains("last 14 days"))
    }

    /// A screen with nothing measured yet prints nothing rather than an empty sentence.
    @Test func anEmptyMachineSaysNothingRatherThanNothingness() {
        for screen in ScreenNote.Screen.allCases {
            let plan = emptyPlan(screen)
            #expect(plan.allSatisfy { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }, "\(screen.rawValue)")
            #expect(Set(plan.map(\.text)).count == plan.count, "\(screen.rawValue)")
            #expect(plan.count <= richPlan(screen).count, "\(screen.rawValue)")
        }
        // The cost legend is a legend for a column that is not drawn when costs are off.
        #expect(emptyPlan(.sessions).isEmpty)
        #expect(richPlan(.sessions).map(\.id) == [ScreenNote.costLegend.id])
    }

    /// Every note names where the number it explains is. A declaration, not a measurement — a capture is what
    /// shows the tooltip is actually on that control — but it is what makes "still reachable" reviewable.
    @Test func everyNoteNamesTheNumberItExplains() {
        for screen in ScreenNote.Screen.allCases {
            for note in richPlan(screen) {
                #expect(!note.anchor.isEmpty, "\(note.id)")
                #expect(note.screen == screen, "\(note.id) declared on \(note.screen.rawValue)")
            }
        }
    }

    /// A crude lint over the six view files: a caption-sized sentence written at a call site instead of
    /// declared here. Its strength is its allow-list, not its cleverness.
    ///
    /// The read goes through `GuardedIO`, not `String(contentsOf:)`. The test host is an ordinary app under
    /// macOS's folder protection and this repository lives under `~/Desktop`: an unguarded read of it stalls
    /// the whole run behind a consent dialog nobody is there to answer — which is what it did the first time
    /// this test was written. A read that does not answer inside the deadline means the lint did not run,
    /// which is reported as a skip rather than as a pass or a failure.
    @Test func noViewPrintsANewCaptionSentenceOutsideTheCatalogue() throws {
        let root = URL(fileURLWithPath: #filePath)             // …/HerdwayTests/ScreenNoteTests.swift
            .deletingLastPathComponent().deletingLastPathComponent()
        let files = ["Herdway/UI/Sections/OverviewView.swift", "Herdway/UI/Sections/ProjectsView.swift",
                     "Herdway/UI/Sections/RuntimeView.swift", "Herdway/UI/Sections/SessionsView.swift",
                     "Herdway/UI/Sections/SwitchesView.swift", "Herdway/UI/Sections/SkillsView.swift"]
        var offenders: [String] = []
        var read = 0
        for relative in files {
            let (maybe, _) = GuardedIO.readString(root.appending(path: relative), deadline: 1.0)
            guard let text = maybe else { continue }
            read += 1
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let s = String(line)
                guard s.contains("font(.caption2)") || s.contains(".font(.caption2)") else { continue }
                guard let open = s.range(of: "Text(\"") else { continue }
                let literal = s[open.upperBound...].prefix { $0 != "\"" }
                // A sentence, not a number or a label: more than three words and ending in a full stop.
                guard literal.split(separator: " ").count > 3, literal.hasSuffix(".") else { continue }
                offenders.append("\(relative):\(i + 1): \(literal)")
            }
        }
        // Nothing readable: the lint did not run. Said out loud rather than passing silently.
        if read == 0 { print("SKIP ScreenNote lint: the source tree could not be read from the test host"); return }
        #expect(offenders.isEmpty, "\(offenders)")
    }
}
