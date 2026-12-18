import Foundation

/// The measured agent the first screen can speak for. The selection is stable across launches: session
/// activity decides first, then the number of projects with a first-turn reading, then the agent name.
/// Only Claude Code gets a vendor/setup split here. The other baselines may be calibrated from a small
/// number of sessions or use a default, so the measured total must not be presented as an exact split.
struct OverviewStartup: Sendable {
    let agent: AgentKind
    let measuredMedian: Int
    let projects: Int
    let contextWindow: Int?
    let claudeSplit: (vendor: Int, yours: Int)?

    static func select(forecasts: [String: ContextForecast], tallies: [AgentKind: AgentSessionTally]) -> OverviewStartup? {
        let candidates: [OverviewStartup] = AgentKind.allCases.compactMap { agent in
            let measured = forecasts.values.filter { $0.agent == agent && $0.measuredMedian != nil }
            guard !measured.isEmpty else { return nil }
            let median = ContextForecast.median(measured.compactMap(\.measuredMedian))
            let windows = Set(measured.map(\.contextWindow))
            let window = windows.count == 1 ? windows.first.flatMap { $0 > 0 ? $0 : nil } : nil
            let split: (vendor: Int, yours: Int)? = agent == .claude
                ? (ContextForecast.median(measured.map(\.vendorBaseline)),
                   ContextForecast.median(measured.map(\.namedControllable))) : nil
            return OverviewStartup(agent: agent, measuredMedian: median, projects: measured.count,
                                   contextWindow: window, claudeSplit: split)
        }
        return candidates.sorted {
            let a = tallies[$0.agent]?.topLevel ?? 0, b = tallies[$1.agent]?.topLevel ?? 0
            if a != b { return a > b }
            if $0.projects != $1.projects { return $0.projects > $1.projects }
            return $0.agent.rawValue < $1.agent.rawValue
        }.first
    }
}

/// A prominent scope warning for numbers made from session records. Quota percentages are read from a
/// separate agent cache; only their session attribution is affected by these failures.
struct OverviewSourceHealth: Sendable, Equatable {
    let agents: [AgentKind]
    let reasons: [String]

    var title: String { "\(Format.list(agents.map(\.displayName))) session data may be incomplete or stale" }
    var detail: String {
        "Session, token, API-rate cost and project totals, plus quota's session breakdown, may include retained records or miss new ones. Quota percentages come from a separate cache."
    }

    static func make(_ coverage: [AgentKind: SessionCoverage]) -> OverviewSourceHealth? {
        var agents: [AgentKind] = []
        var reasons: [String] = []
        for agent in AgentKind.allCases {
            guard let c = coverage[agent] else { continue }
            let affected = c.storeUnreadable || c.storeWindowMismatch == true || c.sourceListingIncomplete == true
                || c.sourceReadIncomplete == true || c.errors > 0
            guard affected else { continue }
            agents.append(agent)
            if let note = c.note, !note.isEmpty { reasons.append("\(agent.displayName): \(note)") }
            else if c.errors > 0 { reasons.append("\(agent.displayName): \(Format.count(c.errors, "source error"))") }
        }
        return agents.isEmpty ? nil : OverviewSourceHealth(agents: agents, reasons: reasons)
    }
}
