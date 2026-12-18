import Foundation

/// The exact build of each agent that Herdway's readers were last checked against, and what that check covered.
///
/// Every number Herdway shows is read from a file an agent wrote, in a format the agent is free to change with
/// its next release. This registry is the smallest honest answer to "can I trust the number after an update":
/// it does not make a newer build compatible or incompatible, it says which build the reading was verified on,
/// so a reader who sees a number that looks wrong knows the first thing to suspect. `DoctorEngine` raises an
/// awareness finding when a locally used agent's build on PATH, or the build that wrote the newest indexed
/// session, is newer. A binary merely on PATH remains listed in Agents without cluttering Doctor.
///
/// Bump an entry only after re-running the fixtures it names against the new build; the date says when.
struct VerifiedVersion: Sendable, Hashable {
    let agent: AgentKind
    let version: String
    let verifiedOn: String
    /// What the verification covered, in the words the Agents section prints.
    let covers: String
    /// The program this build number belongs to, for an agent shipped as two with numbers of their own: Antigravity's
    /// `agy` (1.2.x) and its app (2.18.x). Nil where the agent has one.
    var binary: String? = nil
}

enum VerifiedVersions {
    static let all: [VerifiedVersion] = [
        VerifiedVersion(agent: .claude, version: "2.1.331", verifiedOn: "2026-12-01",
                        covers: "transcript usage, endings, edits, commands and effort fields, cachedUsageUtilization and its limits array, lastSessionMetrics, the 1% skill listing budget, skillOverrides and per-project disabledMcpServers"),
        VerifiedVersion(agent: .codex, version: "0.172.0", verifiedOn: "2026-12-01",
                        covers: "token_count, rate_limits, endings, edits and commands in rollouts, state_5.sqlite threads and edges, the 2% skill metadata budget, config.toml switches and startup_timeout_sec"),
        VerifiedVersion(agent: .antigravity, version: "1.5.21", verifiedOn: "2026-12-02",
                        covers: "conversation_summaries.db, conversations/*.db steps (including step_type 132 call_mcp_tool, edit_file and write_file) and gen_metadata usage, brain transcripts, /usage quota report, ~/.gemini/config (mcp_config.json, hooks.json, skills, plugins, workflows, projects), GEMINI.md, AGENTS.md and .agents/rules; seven-day edit coverage and unverified file tools in COMPATIBILITY_RECEIPT.md",
                        binary: "agy"),
        VerifiedVersion(agent: .antigravity, version: "2.36.0", verifiedOn: "2026-12-02",
                        covers: "conversation_summaries.db, conversations/*.db steps (including edit_file and write_file) and gen_metadata usage, brain transcripts, ~/.gemini/config (mcp_config.json, hooks.json, skills, plugins, workflows, projects), GEMINI.md, AGENTS.md and .agents/rules; seven-day edit coverage and unverified file tools in COMPATIBILITY_RECEIPT.md",
                        binary: "Antigravity.app"),
        VerifiedVersion(agent: .copilot, version: "1.0.54", verifiedOn: "2026-09-14",
                        covers: "mcp-config.json, agents and skills, session-store.db"),
    ]

    /// Operation-specific receipts can advance independently of the transcript and quota readers.
    static func nativeRouteEvidence(for agent: AgentKind) -> String {
        switch agent {
        case .claude: "Claude Code 2.1.331 accepted and read back a local MCP definition."
        case .codex: "Codex 0.172.0 accepted and read back a local MCP definition."
        case .copilot: "Copilot CLI 1.0.54 lists /skills and /mcp in its command help."
        case .cursor: "Cursor 3.31.15 advertises native MCP configuration in its launcher."
        case .antigravity: "agy 1.5.21 lists agents, answers /usage with zero turns, and supports MCP and plugin switches."
        case .opencode: "OpenCode 1.14.29 listed an MCP server and both fixture skills in a locally signed test copy."
        }
    }

    /// The entry for the program at `cliPath` where the agent has one per program, else the agent's first.
    static func entry(for agent: AgentKind, cliPath: String? = nil) -> VerifiedVersion? {
        let entries = all.filter { $0.agent == agent }
        let name = cliPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        return entries.first { $0.binary != nil && $0.binary == name } ?? entries.first
    }

    /// Numeric compare of dotted versions; a pre-release suffix (`0.154.0-alpha.6.2`) ranks below its release
    /// and above the previous one, which is what a reader expects and all this needs. Unparseable strings
    /// compare as equal to everything, so a version Herdway cannot read never raises a finding by accident.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        guard let l = parse(lhs), let r = parse(rhs) else { return .orderedSame }
        for i in 0..<max(l.core.count, r.core.count) {
            let a = i < l.core.count ? l.core[i] : 0, b = i < r.core.count ? r.core[i] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        switch (l.preRelease, r.preRelease) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case (let a?, let b?): return comparePreRelease(a, b)
        }
    }

    private static func comparePreRelease(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lp = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rp = rhs.split(separator: ".", omittingEmptySubsequences: false)
        for i in 0..<min(lp.count, rp.count) {
            if lp[i] == rp[i] { continue }
            if let li = Int(lp[i]), let ri = Int(rp[i]) {
                if li != ri { return li < ri ? .orderedAscending : .orderedDescending }
                continue
            }
            // SemVer 2.0 §11.4: numeric identifiers have lower precedence than non-numeric identifiers.
            let lNum = Int(lp[i]) != nil, rNum = Int(rp[i]) != nil
            if lNum != rNum { return lNum ? .orderedAscending : .orderedDescending }
            return lp[i] < rp[i] ? .orderedAscending : .orderedDescending
        }
        if lp.count == rp.count { return .orderedSame }
        return lp.count < rp.count ? .orderedAscending : .orderedDescending
    }

    static func isNewer(_ candidate: String, than baseline: String) -> Bool {
        compare(candidate, baseline) == .orderedDescending
    }

    private static func parse(_ raw: String) -> (core: [Int], preRelease: String?)? {
        // "codex-cli 0.148.0", "2.1.257 (Claude Code)", "v0.43.0" all carry one dotted number.
        guard let range = raw.range(of: #"\d+(\.\d+)+(-[0-9A-Za-z.]+)?"#, options: .regularExpression) else { return nil }
        let text = String(raw[range])
        let parts = text.split(separator: "-", maxSplits: 1).map(String.init)
        let core = parts[0].split(separator: ".").compactMap { Int($0) }
        guard !core.isEmpty else { return nil }
        return (core, parts.count > 1 ? parts[1] : nil)
    }

    /// The newest build that wrote an indexed session of this agent, by the session's start time, so the
    /// finding can name the version that produced the numbers on screen rather than only the one on PATH.
    static func newestRecordedVersion(for agent: AgentKind, in sessions: [SessionRecord]) -> (version: String, at: Date)? {
        var best: (String, Date)? = nil
        for s in sessions where s.agent == agent {
            guard let v = s.cliVersion, !v.isEmpty, let at = s.startedAt ?? s.endedAt else { continue }
            if best == nil || at > best!.1 { best = (v, at) }
        }
        return best
    }

    /// One finding per locally used agent whose build on PATH, or whose newest recorded session, is newer
    /// than the verified one. Awareness only: it offers nothing to change.
    static func findings(agents: [AgentStatus], sessions: [SessionRecord]) -> [DoctorFinding] {
        var out: [DoctorFinding] = []
        let recordedAgents = Set(sessions.map(\.agent))
        for agent in AgentKind.allCases {
            let status = agents.first { $0.kind == agent }
            guard let entry = entry(for: agent, cliPath: status?.cliPath) else { continue }
            var newer: [String] = []
            if let installed = status,
               (installed.homeExists || recordedAgents.contains(entry.agent)),
               let v = installed.version, isNewer(v, than: entry.version) {
                newer.append("the build on PATH is \(v)")
            }
            if let recorded = newestRecordedVersion(for: entry.agent, in: sessions), isNewer(recorded.version, than: entry.version) {
                newer.append("the newest indexed session was written by \(recorded.version) on \(Format.date(recorded.at))")
            }
            guard !newer.isEmpty else { continue }
            let name = entry.agent.displayName
            let what = newer.joined(separator: "; ")
            out.append(DoctorFinding(
                id: "version.unverified.\(entry.agent.rawValue)", severity: .info, category: .config, agent: entry.agent,
                title: "\(name) has moved past the build Herdway was checked on (\(entry.version))",
                detail: "\(what.prefix(1).uppercased() + what.dropFirst()). Herdway's readers were verified on \(name) \(entry.version) on \(entry.verifiedOn). The numbers are read the same way; if one of them looks wrong, this is the first thing to suspect.",
                evidence: ["Verified: \(entry.covers)"], paths: [], fixes: [], reclaimBytes: nil, limitation: .vendorFormat))
        }
        return out
    }
}
