import Testing
import Foundation
@testable import Herdway

/// Each of these trapped before 2026-10-18 — `Int(...)` of a date-derived value a corrupt record had made huge — and a
/// trap ends the whole test process, so they live apart from the regressions that fail by assertion.
@Suite struct DateConversionTrapTests {
    @Test func aDateFarOutsideTheCalendarReachesNoTrappingConversion() {
        let far = Date(timeIntervalSince1970: 1e297)
        #expect(!GitPass.signature(paths: ["/p/a.swift"], newest: far).isEmpty)
        #expect(GitCommands.log(since: far).contains { $0.hasPrefix("--since-as-filter=") })
        var tally = AgentSessionTally()
        tally.oldestAnchor = far
        #expect(tally.indexedSpanDays == 0)
        var coverage = SessionCoverage()
        coverage.storeOldest = far
        #expect(coverage.storeDepthDays() == 0)
        var record = ActivityFixtures.record("s", agent: .claude, at: Date(timeIntervalSince1970: 1_790_000_000), project: "/code/app", parent: nil)
        record.endings = [TurnEnding(kind: .limit, code: "rate_limit", window: .session, resetsAt: far,
                                     at: Date(timeIntervalSince1970: 1_790_000_000), record: 1)]
        #expect(LimitEvent.build([record]).count == 1)
    }
}
