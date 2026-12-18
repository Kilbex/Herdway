import Combine
import Foundation
import Testing
@testable import Herdway

private struct Plan29Notices: NoticeDelivery {
    func authorization() async -> NoticeAuthorization { .denied }
    func requestAuthorization() async -> Bool { false }
    func post(_ notice: QuotaNotice) async -> Bool { false }
    func cancel(_ ids: [String]) async {}
}

@Suite(.sandboxedWrites)
struct Plan29SavingsTests {
    @Test @MainActor func decidedOrDismissedOfferDoesNotSearchSessions() {
        var evaluations = 0
        func recentSwitch() -> Bool { evaluations += 1; return true }
        // Keep the calls outside #expect: its diagnostic macro captures arguments eagerly.
        let decided = WorkNotesSuggestion.shouldOffer(decisionMade: true, dismissed: false,
                                                      installedCount: 1, hasRecentSwitch: recentSwitch())
        let dismissed = WorkNotesSuggestion.shouldOffer(decisionMade: false, dismissed: true,
                                                        installedCount: 1, hasRecentSwitch: recentSwitch())
        let multiple = WorkNotesSuggestion.shouldOffer(decisionMade: false, dismissed: false,
                                                       installedCount: 2, hasRecentSwitch: recentSwitch())
        #expect(!decided && !dismissed && multiple)
        #expect(evaluations == 0)
        let recent = WorkNotesSuggestion.shouldOffer(decisionMade: false, dismissed: false,
                                                     installedCount: 1, hasRecentSwitch: recentSwitch())
        #expect(recent)
        #expect(evaluations == 1)
    }

    @Test @MainActor func unchangedAvailabilityDoesNotPublish() async {
        let defaults = TestDefaults.make("quiet-availability")
        let model = AppModel(preferences: Preferences(defaults: defaults))
        model.availability = HerdwayAvailability(defaults: defaults)
        model.noticeDelivery = Plan29Notices()
        await model.refreshAvailability()
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        await model.refreshAvailability()
        #expect(changes == 0)
        withExtendedLifetime(subscription) {}
    }

    @Test func deniedDiscoveryRowsRefreshOncePerMinuteAndDropExitedPids() {
        var cache = NativeProcessSampler.RestrictedRowsCache()
        var reads: [[Int32]] = []
        func read(_ pids: [Int32]) -> [ProcessMonitor.PSRow] {
            reads.append(pids)
            // An oversized ps query can return extra rows. They must not replace accessible rows.
            return (pids + [999]).map {
                ProcessMonitor.PSRow(pid: $0, ppid: 0, cpu: 0, rss: 1, elapsed: 1, args: "fixture")
            }
        }
        #expect(cache.rows(pids: [1, 2], uptime: 100, read: read).map(\.pid) == [1, 2])
        #expect(cache.rows(pids: [1, 2], uptime: 110, read: read).map(\.pid) == [1, 2])
        #expect(reads == [[1, 2]])
        #expect(cache.rows(pids: [1, 3], uptime: 159, read: read).map(\.pid) == [1])
        #expect(reads.count == 1)
        #expect(cache.rows(pids: [1, 3], uptime: 160, read: read).map(\.pid) == [1, 3])
        #expect(reads == [[1, 2], [1, 3]])
        #expect(cache.rows(pids: [], uptime: 170, read: read).isEmpty)
        #expect(cache.rows(pids: [1], uptime: 180, read: read).isEmpty)
        #expect(cache.rows(pids: [1], uptime: 220, read: read).map(\.pid) == [1])
        #expect(reads.count == 3)
    }

    @Test func explicitPIDQueriesStillResolveDeniedProcesses() throws {
        let sampler = NativeProcessSampler()
        _ = sampler.rows(query: .all)
        let first = try #require(sampler.rows(query: .pids([1])).first)
        let second = try #require(sampler.rows(query: .pids([1])).first)
        #expect(first.pid == 1 && second.pid == 1)
        #expect(!second.args.isEmpty)
    }
}
