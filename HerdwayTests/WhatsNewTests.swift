import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Herdway

// T84 (docs/LIVE_PLAN.md): a copy that has been opened before says, once, that this build is new — and a first
// launch, which the welcome owns, never does.

@Suite struct WhatsNewTests {
    @Test func aFirstLaunchHasNothingNewToCompareWith() {
        #expect(!WhatsNew.isDue(seen: 0, openedBefore: false))
        #expect(WhatsNew.isDue(seen: 0, openedBefore: true))
        #expect(!WhatsNew.isDue(seen: WhatsNew.edition, openedBefore: true))
        // A copy that saw a later list — a newer build was opened, then this one again — has nothing to add.
        #expect(!WhatsNew.isDue(seen: WhatsNew.edition + 1, openedBefore: true))
        #expect(WhatsNew.isDue(seen: 1, openedBefore: true, edition: 2))
    }

    /// Each item is something a person can go and see, said in at most sixty words, with nowhere named twice
    /// under two ids and no promise or exclamation.
    @Test func everyItemIsShortAndGoesSomewhere() {
        #expect(WhatsNew.edition >= 1)
        #expect(!WhatsNew.items.isEmpty && WhatsNew.items.count <= 6)
        #expect(Set(WhatsNew.items.map(\.id)).count == WhatsNew.items.count)
        #expect(Set(WhatsNew.items.map(\.title)).count == WhatsNew.items.count)
        for item in WhatsNew.items {
            let words = item.text.split(whereSeparator: \.isWhitespace).count
            #expect(words <= 60, "\(item.id): \(words) words")
            #expect(!item.title.isEmpty && !item.symbol.isEmpty)
            #expect(item.action.hasPrefix("Open "), "\(item.id): \(item.action)")
            #expect(NavDestination.all.contains(item.destination), "\(item.id) goes nowhere the palette knows")
            for banned in ["!", " will ", "guarantee", "always know"] {
                #expect(!(item.title + " " + item.text).contains(banned), "\(item.id) says \"\(banned)\"")
            }
            // The symbol exists on this Mac: a missing SF Symbol draws an empty tile.
            #expect(NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) != nil, "\(item.symbol) is not a symbol")
        }
        // 2.3.0 announces carrying work between agents, shared skills and a badge that counts what is the user's.
        #expect(WhatsNew.edition == 8)
        #expect(WhatsNew.items.map(\.id) == ["continue-other-agent", "shared-skills", "needs-you"])
    }

    /// Each item names where the thing happens and what it does, without promising that the next agent
    /// succeeds or that every skill is reached.
    @Test func theItemsNameTheirScope() throws {
        let continuation = try #require(WhatsNew.items.first { $0.id == "continue-other-agent" })
        #expect(continuation.destination.section == .sessions)
        #expect(continuation.text.contains("whichever you have installed") && continuation.text.contains("work note"))
        #expect(continuation.text.contains("same folder") && continuation.text.contains("Terminal"))
        let skills = try #require(WhatsNew.items.first { $0.id == "shared-skills" })
        #expect(skills.text.contains(".agents/skills") && skills.text.contains(".claude/skills") && skills.text.contains("2.1.277"))
        for item in WhatsNew.items {
            for banned in ["outage", "unsafe", "dangerous", "harmless", " safe", "broke", "forgot", "left behind", "switch to", "instead", "subscription", "billed", "release-ready", "user-tested"] {
                #expect(!item.text.lowercased().contains(banned), "\(item.id) says \"\(banned)\"")
            }
        }
    }

    /// The sidebar pulse says it once the scan is quiet and nothing waits — before the Doctor's count, which will still be
    /// there tomorrow — and shows welcome artwork rather than inspection while saying it.
    @Test func pulseSaysItBetweenWhatWaitsAndWhatTheDoctorCounts() {
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 4, live: 2, whatsNew: true) == WhatsNew.companionLine)
        #expect(WorkspacePulseCard.line(scanning: "Reading sessions…", attention: 4, live: 2, whatsNew: true) == "Reading sessions…")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 4, live: 2, waiting: ["atlas-web"], whatsNew: true) == "atlas-web is waiting for you.")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 4, live: 2, whatsNew: false) == "4 things need you.")
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 4, whatsNew: true) == .welcome)
        #expect(WorkspacePulseCard.artwork(scanning: true, attention: 4, whatsNew: true) == .inspect)
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 4, waiting: 1, whatsNew: true) == .inspect)
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 4) == .inspect)
    }
}

@MainActor
@Suite(.sandboxedWrites) struct WhatsNewModelTests {
    private func model(_ edit: (inout Preferences.Stored) -> Void) -> AppModel {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("whatsnew"))!
        var stored = Preferences.Stored()
        edit(&stored)
        defaults.set((try? JSONEncoder().encode(stored)) ?? Data(), forKey: "herdway.preferences.v1")
        return AppModel(preferences: Preferences(defaults: defaults))
    }

    @Test func aCopyOpenedBeforeSaysThisBuildIsNewUntilTheListIsOpened() {
        let model = model { $0.firstLaunchDone = true }
        #expect(!model.whatsNewDue)   // nothing is decided until the app starts
        model.decideWhatsNew()
        #expect(model.whatsNewDue)
        model.markWhatsNewSeen()
        #expect(!model.whatsNewDue)
        #expect(model.preferences.whatsNewSeen == WhatsNew.edition)
        // And the next launch has nothing to say.
        model.decideWhatsNew()
        #expect(!model.whatsNewDue)
    }

    @Test func aFirstLaunchIsNeverTold() {
        let model = model { _ in }
        model.decideWhatsNew()
        #expect(!model.whatsNewDue)
        // Answering the welcome marks this build's list read: it is not offered a minute later, nor at the next launch.
        model.finishWelcome(autoBench: false)
        #expect(model.preferences.whatsNewSeen == WhatsNew.edition)
        model.decideWhatsNew()
        #expect(!model.whatsNewDue)
    }

    /// Reopening the welcome from the Help menu on a copy that has been open for months answers it a second time;
    /// that must not mark an unread list as read.
    @Test func reopeningTheWelcomeDoesNotMarkTheListRead() {
        let model = model { $0.firstLaunchDone = true }
        model.finishWelcome(autoBench: true)
        #expect(model.preferences.whatsNewSeen == 0)
        model.decideWhatsNew()
        #expect(model.whatsNewDue)
    }

    /// A list this copy has already seen, or a later one, is not announced.
    @Test func anEditionAlreadySeenIsNotAnnounced() {
        let model = model { $0.firstLaunchDone = true; $0.whatsNewSeen = WhatsNew.edition }
        model.decideWhatsNew()
        #expect(!model.whatsNewDue)
    }

    @Test func theListRenders() throws {
        for scheme in [ColorScheme.light, .dark] {
            let view = WhatsNewView().environmentObject(model { $0.firstLaunchDone = true })
                .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
            try renderForReview(view, size: NSSize(width: 560, height: 900), name: "whats-new-\(scheme == .light ? "light" : "dark")")
        }
    }
}
