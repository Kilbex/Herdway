import Foundation

/// One reading of the number a fix is about.
///
/// `budget` is the denominator the section already prints beside it — the skill-listing budget, the context
/// window — so the card can say "30 % → 28 % of budget" without a second definition of the share.
struct FixValue: Codable, Hashable, Sendable {
    enum Unit: String, Codable, Sendable { case chars, tokens, milliseconds, bytes, count }
    /// Whether the number was measured from the agent's own records or forecast from files on disk. A
    /// forecast never becomes a measurement by being re-run: only a new session measures a startup context.
    enum Confidence: String, Codable, Sendable { case measured, estimated }

    var value: Double
    var unit: Unit
    var budget: Double?
    var confidence: Confidence

    var share: Double? {
        guard let budget, budget > 0, value.isFinite else { return nil }
        return value / budget
    }

    var text: String {
        switch unit {
        case .chars: return value.clampedInt.formatted() + " chars"
        case .tokens: return Format.tokens(value.clampedInt)
        case .milliseconds: return Format.millis(value)
        case .bytes: return Format.bytes(Int64(value.clampedInt))
        case .count: return value.clampedInt.formatted()
        }
    }
}

/// What to re-measure after a fix, and where the number comes from.
///
/// Every case names a value the scan already publishes. Nothing here computes a number of its own: a second
/// implementation of a figure the sections show is exactly how two parts of Herdway come to disagree.
struct FixMetric: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// `ContextForecast.skillListingChars` against its budget.
        case skillListing
        /// How many skill descriptions the agent drops from the listing.
        case culledSkills
        /// `ContextForecast.estimatedTotal` — always an estimate; see `Confidence`.
        case startupContext
        /// `MCPBenchResult.initializeMs` for one server.
        case mcpColdStart
        /// Bytes still on disk at the paths this fix names. Deliberately not the Doctor's global reclaimable
        /// total: attributing a movement in a cross-finding aggregate to one fix is a cause nobody measured.
        case bytesOnDisk
        /// How many of the processes this fix named are still running. The pids the fix signalled, not every
        /// orphan on the machine: another agent spawning or reaping one in the same second is not this fix.
        case orphanProcesses
        /// Whether the finding was still reported when this was sampled. The outcome check also requires a
        /// fresh, relevant source read; absence in a failed scan alone cannot establish resolution.
        case findingOpen
    }

    var kind: Kind
    var label: String
    var forecastKey: String?
    var serverID: String?
    var findingID: String?
    var paths: [String] = []
    var pids: [Int32] = []

    /// Everything a metric can be sampled from, assembled by the model from its own published properties.
    struct Source: Sendable {
        var forecasts: [String: ContextForecast] = [:]
        var bench: [String: MCPBenchResult] = [:]
        var findings: [DoctorFinding] = []
        var runningPIDs: Set<Int32> = []
        var checkedAt: Date? = nil
        var runtimeCheckedAt: Date? = nil
        var unreadablePaths: Set<String> = []
        var incompleteSessionAgents: Set<AgentKind> = []
        var currentBenchFingerprints: [String: String] = [:]
    }

    func sample(from source: FixMetric.Source) -> FixValue? {
        switch kind {
        case .skillListing:
            guard let key = forecastKey, let f = source.forecasts[key] else { return nil }
            return FixValue(value: Double(f.skillListingChars),
                            unit: f.skillListingUnit == "tokens" ? .tokens : .chars,
                            budget: f.skillListingBudgetChars > 0 ? Double(f.skillListingBudgetChars) : nil,
                            confidence: .estimated)
        case .culledSkills:
            guard let key = forecastKey, let f = source.forecasts[key] else { return nil }
            return FixValue(value: Double(f.culledSkills.count), unit: .count, budget: nil, confidence: .estimated)
        case .startupContext:
            guard let key = forecastKey, let f = source.forecasts[key] else { return nil }
            // Always the forecast, never the measured median, on both sides of the arrow. Mixing them would
            // put a documented, unattributed residual on the arrow and call it the effect of the fix.
            return FixValue(value: Double(f.estimatedTotal), unit: .tokens,
                            budget: Double(f.contextWindow), confidence: .estimated)
        case .mcpColdStart:
            guard let id = serverID, let b = source.bench[id], b.ok else { return nil }
            return FixValue(value: b.initializeMs, unit: .milliseconds, budget: nil, confidence: .measured)
        case .bytesOnDisk:
            guard !paths.isEmpty else { return nil }
            let total = paths.reduce(Int64(0)) { $0 + FS.bytesOnDisk(URL(fileURLWithPath: $1)) }
            return FixValue(value: Double(total), unit: .bytes, budget: nil, confidence: .measured)
        case .orphanProcesses:
            guard !pids.isEmpty else { return nil }
            let alive = pids.filter { source.runningPIDs.contains($0) }.count
            return FixValue(value: Double(alive), unit: .count, budget: nil, confidence: .measured)
        case .findingOpen:
            guard let id = findingID else { return nil }
            return FixValue(value: source.findings.contains { $0.id == id } ? 1 : 0, unit: .count,
                            budget: nil, confidence: .measured)
        }
    }
}

/// A recheck may only reassure when the affected source was read after the change. A finding absent from an
/// incomplete scan, or a cached MCP benchmark from before the edit, cannot establish an effect.
enum FixVerification {
    static func check(_ record: FixRecord, source: FixMetric.Source, undo: UndoState) -> FixOutcome.Check {
        if record.undoneAt != nil { return .undone }
        if record.undoneWriteCount > 0 { return .couldNotVerify("Undo did not finish; retry the remaining files.") }
        if !record.applyFinished { return .couldNotVerify("The change did not finish; inspect the saved files before retrying.") }
        if case .unchecked = undo, !record.writes.isEmpty {
            return .couldNotVerify("The affected files were outside the last change-check window.")
        }
        if case .changedSinceFix = undo { return .couldNotVerify("The affected file changed after Herdway saved it.") }
        if case .unreadable = undo { return .couldNotVerify("The affected file could not be read after the change.") }
        let checkedAt: Date?
        switch record.fixKind {
        case .terminateProcess, .terminateProcesses: checkedAt = source.runtimeCheckedAt
        default: checkedAt = source.checkedAt
        }
        guard let checkedAt, checkedAt >= record.appliedAt else { return .savedPending }

        let paths = record.checkPaths.isEmpty ? record.writes.map(\.path) : record.checkPaths
        if paths.contains(where: { path in source.unreadablePaths.contains(where: { failed in
            path == failed || path.hasPrefix(failed + "/") || failed.hasPrefix(path + "/")
        }) }) {
            return .couldNotVerify("An affected source could not be read in the recheck.")
        }
        if let agent = record.agent, requiresSessions(record.findingID), source.incompleteSessionAgents.contains(agent) {
            return .couldNotVerify("\(agent.displayName) session evidence was incomplete in the recheck.")
        }
        for metric in record.metrics {
            if metric.kind == .mcpColdStart, let id = metric.serverID {
                guard let bench = source.bench[id], bench.ok, bench.date >= record.appliedAt,
                      bench.configFingerprint == source.currentBenchFingerprints[id] else {
                    return .couldNotVerify("MCP start-up time has not been benched for the current configuration since the change.")
                }
            }
            if metric.kind != .findingOpen && metric.sample(from: source) == nil {
                return .couldNotVerify("A number needed for this check was unavailable.")
            }
        }
        if let id = record.findingID {
            return source.findings.contains(where: { $0.id == id }) ? .issueRemains : .complete
        }
        return record.metrics.isEmpty ? .couldNotVerify("No diagnostic check was attached to this change.") : .complete
    }

    private static func requiresSessions(_ id: String?) -> Bool {
        guard let id else { return false }
        return ["mcp.unused", "mcp.errors", "skill.unused", "skill.reach", "context.reread", "context.heavy",
                "transcript.huge", "history.retention", "prompts.repeated"].contains(where: id.hasPrefix)
    }
}

extension FixMetric {
    /// Which numbers a fix moves. One table, exhaustive over `FixKind`, so a new kind has to say what it
    /// changes rather than silently inheriting someone else's number.
    ///
    /// A fix that changes nothing on disk — reveal, open, copy — gets no metric and no ledger record, so the
    /// card shows nothing rather than a line that never moves.
    static func forFix(_ fix: FixAction, finding: DoctorFinding?) -> [FixMetric] {
        var out: [FixMetric] = []
        switch fix.kind {
        case .reveal, .openInEditor, .openURL, .copyCommand, .openSessions, .copyHandoffNote:
            return []
        case .trash(let path):
            out.append(FixMetric(kind: .bytesOnDisk, label: "On disk", paths: [path]))
        case .trashMany(let paths):
            out.append(FixMetric(kind: .bytesOnDisk, label: "On disk", paths: paths))
        case .terminateProcess(let pid, _):
            out.append(FixMetric(kind: .orphanProcesses, label: "Still running", pids: [pid]))
        case .terminateProcesses(let pids, _):
            out.append(FixMetric(kind: .orphanProcesses, label: "Still running", pids: pids))
        default:
            // Everything that edits a config: take whatever the finding said its own numbers were. A finding
            // knows which forecast and which server it is about; a fix on its own does not.
            out.append(contentsOf: finding?.metrics ?? [])
        }
        if let finding {
            out.append(FixMetric(kind: .findingOpen, label: "Finding", findingID: finding.id))
        }
        return out
    }
}
