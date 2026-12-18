import Combine
import Foundation
import Testing
@testable import Herdway

/// Opt-in paired Release probe. Measures command scheduling during list preparation, not displayed-frame latency.
@MainActor @Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_OPTION2_PROBE"] == "1"))
struct ScanNavigationResourceTests {
    @Test func navigationDuringListPreparation() async throws {
        let model = AppModel(), index = ScanInteractionResourceTests.index(count: 12_000)
        var publications = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        #expect(await model.publishSessionIndex(index, revision: 1))
        let publicationNotifications = publications
        var delays: [Double] = [], durations: [Double] = []
        var counts: [Int] = []
        var scopeCounts: [Int] = [], chipTotals: [Int] = [], projectCounts: [Int] = []
        for query in [SessionQuery(), SessionQuery(search: "conversation 1"), SessionQuery(project: .folder("/fixture/project-1"))] {
            let start = ContinuousClock.now
            let command = Task { @MainActor in
                model.navigate(to: .agents)
                return Self.seconds(start.duration(to: .now))
            }
#if HERDWAY_OPTION2_BASELINE
            let rows = SessionsView.rowSet(index.sessions, search: query.search, agent: query.agent,
                                           hideChildRuns: query.hideChildRuns, showEmpty: query.showEmpty,
                                           sortOrder: query.sortOrder, scope: query.project)
            let scope = SessionsView.searchScope(index.sessions, agent: query.agent, hideChildRuns: query.hideChildRuns,
                                                 showEmpty: query.showEmpty, scope: query.project)
            let chips = SessionsView.chipCounts(index.sessions, agent: query.agent, day: nil,
                                                listed: nil, matches: model.recordedFacts.chipMatches,
                                                search: query.search, scope: query.project)
            let projects = SessionProjectOption.build(index.sessions)
            counts.append(rows.rows.count)
            scopeCounts.append(scope.sessions.count)
            chipTotals.append(chips.values.reduce(0, +))
            projectCounts.append(projects.count)
#else
            let key = SessionListPresentation.Key(version: model.sessionState.version, query: query)
            let input = SessionListPresentation.Input(key: key, snapshot: model.sessionState.snapshot, findings: [:])
            await model.sessionList.prepare(key: key) { try SessionListPresentation.build(input) }
            let value = try #require(model.sessionList.entry).value
            counts.append(value.rows.rows.count)
            scopeCounts.append(value.scope.sessions.count)
            chipTotals.append(value.chips.values.reduce(0, +))
            projectCounts.append(model.sessionState.snapshot.presentation.projectOptions.count)
#endif
            durations.append(Self.seconds(start.duration(to: .now)))
            delays.append(await command.value)
            #expect(model.sectionRequest == .agents)
        }
        withExtendedLifetime(subscription) {}
        #expect(counts == [12_000, 3_111, 300])
        #expect(scopeCounts == [12_000, 12_000, 300])
        #expect(chipTotals == [0, 0, 0] && projectCounts == [40, 40, 40])
        let payload: [String: Any] = ["records": 12_000, "commandDelaySeconds": delays,
                                      "preparationSeconds": durations, "rowCounts": counts,
                                      "scopeCounts": scopeCounts, "chipTotals": chipTotals, "projectCounts": projectCounts,
                                      "workspacePublicationNotifications": publicationNotifications,
                                      "physicalFootprintBytes": Memory.physicalFootprint()]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        print("SCAN_OPTION2 \(String(decoding: data, as: UTF8.self))")
    }

    private static func seconds(_ value: Duration) -> Double {
        Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
    }
}
