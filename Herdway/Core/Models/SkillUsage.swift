import Foundation

/// The recorded invocation name includes its namespace. Neither source identifies a physical SKILL.md.
struct SkillUse: Codable, Hashable, Sendable {
    enum Source: String, Codable, Sendable { case nativeCounter, indexedSessions }
    var agent: AgentKind
    var name: String
    var source: Source
    var count: Int
    var last: Date?
    var project: String? = nil
    var first: Date? = nil
}

struct SkillUsageCoverage: Codable, Hashable, Sendable {
    var sessions: Int
    var requestedDays: Int?
    var incomplete: Bool
    var oldest: Date?
    var newest: Date?
}

struct SkillUsageSummary: Codable, Hashable, Sendable {
    var assigned: [SkillUse] = []
    var ambiguous: [SkillUse] = []
    var coverage: [AgentKind: SkillUsageCoverage] = [:]

    func selecting(_ agent: AgentKind?) -> Self {
        guard let agent else { return self }
        return Self(assigned: assigned.filter { $0.agent == agent }, ambiguous: ambiguous.filter { $0.agent == agent },
                    coverage: coverage.filter { $0.key == agent })
    }

    /// Native lifetime counters overlap indexed events. Distinct tools do not. Alias counters may overlap too.
    static func count(_ uses: [SkillUse]) -> Int {
        Dictionary(grouping: uses, by: \.agent).values.reduce(0) { total, entries in
            let native = entries.filter { $0.source == .nativeCounter }.map(\.count).max() ?? 0
            let indexed = entries.filter { $0.source == .indexedSessions }.reduce(0) { adding($0, $1.count) }
            return adding(total, max(native, indexed))
        }
    }
    static func adding(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(max(0, b))
        return overflow ? Int.max : sum
    }
    var count: Int? {
        guard ambiguous.isEmpty else { return nil }
        guard !assigned.isEmpty || coverage.values.contains(where: { $0.sessions > 0 }) else { return nil }
        return Self.count(assigned)
    }
    var last: Date? { ambiguous.isEmpty ? assigned.compactMap(\.last).max() : nil }
    var label: String {
        if !ambiguous.isEmpty { return "Recorded name use; copy unassigned" }
        guard let count else { return "Usage unavailable" }
        if count == 0 { return "No recorded use" + (coverage.values.contains(where: \.incomplete) ? " (partial history)" : "") }
        return "At least \(count.formatted()) recorded uses"
    }
    var detail: String {
        var lines = (assigned + ambiguous).sorted { ($0.agent.rawValue, $0.name, $0.source.rawValue, $0.project ?? "") < ($1.agent.rawValue, $1.name, $1.source.rawValue, $1.project ?? "") }.map { use in
            let source = use.source == .nativeCounter ? "native cumulative counter" : "indexed session occurrences"
            let scope = use.project.map { " · \(FS.abbreviate($0))" } ?? " · project not recorded"
            return "\(use.agent.displayName) · \(use.name): \(use.count.formatted()) · \(source)\(scope)"
                + (use.last.map { " · last \(Format.date($0))" } ?? "")
        }
        for agent in coverage.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let c = coverage[agent] else { continue }
            lines.append("\(agent.displayName): \(c.sessions) indexed sessions"
                         + (c.requestedDays.map { " in the requested \($0)-day window" } ?? "")
                         + (c.incomplete ? " · partial history" : "")
                         + (c.oldest.map { " · from \(Format.date($0))" } ?? "")
                         + (c.newest.map { " to \(Format.date($0))" } ?? ""))
        }
        if !ambiguous.isEmpty { lines.append("Several discovered copies match this tool and name. These uses are not assigned to any one copy.") }
        if lines.isEmpty { lines.append("No supported usage counters or indexed skill history are available for this tool.") }
        lines.append("Counts follow recorded names, not proof that this file was loaded. Native counters and indexed occurrences overlap and are never added together. Missing or deleted history cannot establish that a skill was never used.")
        return lines.joined(separator: "\n")
    }
}

extension SkillRecord {
    func recordedUsage(for agent: AgentKind? = nil) -> SkillUsageSummary {
        (usageSummary ?? SkillUsageSummary()).selecting(agent)
    }
}

enum SkillUsageAttribution {
    static func names(skill: SkillRecord, binding: SkillSourceBinding) -> Set<String> {
        if binding.agent == .claude, skill.name.hasPrefix(ClaudeSkillListing.syncedNamespace + ":") {
            return [skill.name]
        }
        let names = Set([skill.name, URL(fileURLWithPath: binding.path).lastPathComponent])
        if let plugin = binding.pluginId?.split(separator: "@").first, !plugin.isEmpty {
            // A bare Claude plugin name refers to a personal skill, not this plugin's skill.
            let qualified = Set(names.map { "\(plugin):\($0)" })
            return binding.agent == .claude ? qualified : qualified.union(names)
        }
        return names
    }

    static func apply(_ usage: UsageSignals, to skills: [SkillRecord]) -> [SkillRecord] {
        struct Candidate { var record: Int; var binding: SkillSourceBinding }
        var candidates: [String: [Candidate]] = [:]
        for (index, skill) in skills.enumerated() {
            for binding in skill.sources {
                for name in names(skill: skill, binding: binding) {
                    candidates[UsageSignals.agentKey(agent: binding.agent, name: name), default: []]
                        .append(Candidate(record: index, binding: binding))
                }
            }
        }
        var summaries = skills.map { skill in
            SkillUsageSummary(coverage: usage.skillCoverage.filter { skill.visibleTo.contains($0.key) })
        }
        for use in usage.skillEvidence {
            let found = (candidates[UsageSignals.agentKey(agent: use.agent, name: use.name)] ?? []).filter {
                // Cumulative counters have no project; retain every matching copy as a candidate.
                use.project == nil || CapabilityResolver.applies($0.binding.projectPath, to: use.project)
            }
            let physical = Set(found.map { $0.binding.physicalPath })
            for index in Set(found.map(\.record)) {
                if physical.count == 1 { summaries[index].assigned.append(use) }
                else { summaries[index].ambiguous.append(use) }
            }
        }
        return skills.enumerated().map { index, skill in
            var result = skill
            result.usageSummary = summaries[index]
            // Clear legacy name-only counts even when no current evidence matched.
            result.usageCount = summaries[index].count ?? 0
            result.lastUsed = summaries[index].last
            return result
        }
    }
}
