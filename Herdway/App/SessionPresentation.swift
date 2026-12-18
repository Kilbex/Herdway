import Foundation
import MemoPierKit

/// One coherent set of derived readings. Building it can walk a large history several times;
/// only assigning the finished values belongs on the main actor.
struct SessionPresentation: Sendable {
    struct Input: Sendable {
        let index: SessionIndex
        let removed: [RemovedSessionSpan]
        let git: GitSnapshot
        var now = Date()
        var memoryScopes: [String: SessionMemoryScope] = [:]
        var memoryLabels = MemoryLabels()
        var live: [LiveSession] = []
        var reviews: [String: FindingReview] = [:]
        var minimumTurnSeconds: Double = 180
    }

    var noProject = 0
    var unknownProject = 0
    var history = HistoryCoverage(requestedDays: 90, agents: [], commonDays: 90, commonStart: .distantPast)
    var totals = ComparableTotals()
    var daily: [DailyTokensChart.Point] = []
    var tallies: [AgentKind: AgentSessionTally] = [:]
    var localActivity = LocalActivity()
    var activity = ActivityCalendar()
    var relationships = SessionRelationships()
    var facts = RecordedFacts()
    var edits = EditFacts()
    var projectOptions: [SessionProjectOption] = []
    var projectSessions: [String: ProjectSessionSummary] = [:]

    var notFollowedUp: [SessionRecord] = []
    var pickupSources: [String: SessionRecord] = [:]

    static let empty = Self()

    static func build(_ input: Input) -> Self {
        let index = input.index, records = index.sessions
        let history = HistoryCoverage.build(coverage: index.coverage, sessions: records,
                                            requestedDays: index.requestedHistoryDays, now: input.now)
        var facts = RecordedFacts.build(records, now: input.now)
        let pickups = MemoryPickups.sources(records, scopes: input.memoryScopes, labels: input.memoryLabels)
        facts.chipMatches[.pickups] = Set(records.filter { SessionChip.pickups.matches($0) }.map(\.id))
        let followups = NotFollowedUp.select(records, scopes: input.memoryScopes, labels: input.memoryLabels, live: input.live, reviews: input.reviews, minimumSeconds: input.minimumTurnSeconds, now: input.now)
        facts.chipMatches[.notFollowedUp] = Set(followups.map(\.id))
        return Self(noProject: SessionProjectScope.noProject.conversationCount(in: records),
                    unknownProject: SessionProjectScope.unknown.conversationCount(in: records),
                    history: history,
                    totals: ComparableTotals.build(sessions: records, since: history.commonStart),
                    daily: AppModel.buildDailyPoints(records), tallies: AgentSessionTally.build(records),
                    localActivity: LocalActivity(index: index, removed: input.removed),
                    activity: ActivityCalendar.build(records: records, history: history,
                                                     indexedAt: index.indexedAt, now: input.now, calendar: .current),
                    relationships: SessionRelationships.build(records),
                    facts: facts, edits: EditFacts.build(records, roots: facts.roots.isEmpty ? nil : facts.roots,
                                                        git: input.git, now: input.now),
                    projectOptions: SessionProjectOption.build(records),
                    projectSessions: ProjectSessionSummary.build(records), notFollowedUp: followups, pickupSources: pickups)
    }

    static func prepare(_ input: Input) async -> Self {
        let worker = Task.detached(priority: .userInitiated) { build(input) }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
