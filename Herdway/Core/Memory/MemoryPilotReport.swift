import Foundation
import MemoPierKit

/// A count-only export. Vendor text, query drafts and label notes never enter this model.
struct MemoryPilotReport {
    static func destinations(_ path: URL) -> (json: URL, markdown: URL) {
        let json = path.pathExtension.lowercased() == "md" ? path.deletingPathExtension().appendingPathExtension("json") : path
        return (json, json.deletingPathExtension().appendingPathExtension("md"))
    }
    static func activity(_ row: MemoryHostActivity) -> MemoryJSON {
        .object(["surface": .string(row.surface.rawValue), "ordinary": .bool(row.surface.ordinary),
            "sessions": .number(Double(row.sessions)), "tools": .number(Double(row.tools)),
            "used_recall": .number(Double(row.usedRecall)), "recalls": .number(Double(row.recalls)),
            "strong": .number(Double(row.strong)), "weak_only": .number(Double(row.weak)), "none": .number(Double(row.none)),
            "unknown": .number(Double(row.unknown)), "saves": .number(Double(row.saves)),
            "by_script": row.scriptCounts,
            "pickups": .number(Double(row.pickups)), "pickup_line_shown": .number(Double(row.pickupLines)),
            "pickup_called": .number(Double(row.pickupCalls)), "pickup_stale": .number(Double(row.stalePickups))])
    }
    static func engineCounts(_ usage: MemoryJSON) -> MemoryJSON {
        func numbers(_ object: MemoryJSON?, _ keys: [String]) -> MemoryJSON {
            .object(Dictionary(uniqueKeysWithValues: keys.map { ($0, object?[$0]?.number.map(MemoryJSON.number) ?? .null) }))
        }
        let versions = usage["recall"]?["by_ranker"]?.object ?? [:]
        let actors = usage["save_activity"]?["by_actor"]?.object ?? [:]
        var saves = numbers(usage["save_activity"], ["revisions", "duplicates"]).object!
        var byActor: [String: MemoryJSON] = [:]
        for actor in ["user", "codex", "claude-code", "claude", "antigravity"] { byActor[actor] = .number(actors[actor]?.number ?? 0) }
        byActor["other"] = .number(actors.filter { byActor[$0.key] == nil }.values.reduce(0) { $0 + ($1.number ?? 0) })
        saves["by_actor"] = .object(byActor)
        var recall = numbers(usage["recall"], ["total", "strong", "weak_only", "none", "followed_by_expand", "unmeasured", "median_ms", "p95_ms"]).object!
        recall["by_ranker"] = .object(versions.filter { ["lex1", "lex2", "unmeasured"].contains($0.key) })
        recall["by_script"] = .object(Dictionary(uniqueKeysWithValues: MemoryHostActivity.scriptKeys.map { key in
            (key, numbers(usage["recall"]?["by_script"]?[key], ["total", "strong", "weak_only", "none", "unmeasured"]))
        }))
        var workNotes = numbers(usage["work_notes"], ["stored", "puts", "startup_lines", "pickups", "pickups_stale", "pickups_empty", "last_put", "last_written"]).object!
        workNotes["on"] = usage["work_notes"]?["on"]?.bool.map(MemoryJSON.bool) ?? .bool(false)
        return .object([
            "sessions": numbers(usage["sessions"], ["opened", "with_recall", "with_save"]), "recall": .object(recall),
            "saves": usage["saves"]?.number.map(MemoryJSON.number) ?? .number(0),
            "save_activity": .object(saves),
            "claude_notes": numbers(usage["claude_notes"], ["followed_folders", "synced_new", "synced_revised", "kept_local"]),
            "memories": numbers(usage["memories"], ["recallable", "owner_approved", "returned_distinct", "never_returned"]),
            "startup": numbers(usage["startup"], ["lines", "units", "limit_units", "median_ms", "p95_ms"]),
            "work_notes": .object(workNotes)
        ])
    }
    static func recalls(_ calls: [(SessionRecord, MemoryCall)], labels: MemoryLabels) -> MemoryJSON {
        let keys = Set(calls.map { MemoryLabels.key($0.0, $0.1) })
        let owner = labels.labels.filter { keys.contains($0.key) }.values
        return .object([
            "total": .number(Double(calls.count)), "sessions_with_recall": .number(Double(Set(calls.map { $0.0.id }).count)),
            "strong": .number(Double(calls.filter { $0.1.outcome == "strong" }.count)),
            "weak_only": .number(Double(calls.filter { $0.1.outcome == "weakOnly" }.count)),
            "none": .number(Double(calls.filter { $0.1.outcome == "none" }.count)),
            "unknown": .number(Double(calls.filter { !["strong", "weakOnly", "none"].contains($0.1.outcome) }.count)),
            "followed_by_expand": .number(Double(calls.filter { $0.1.expandedLater }.count)),
            "labels": .object(["total": .number(Double(owner.count)), "helped": .number(Double(owner.filter { $0.value == "helped" }.count)),
                "not_relevant": .number(Double(owner.filter { $0.value == "notRelevant" }.count)), "missed": .number(Double(owner.filter { $0.value == "missed" }.count)),
                "share_labelled": .number(calls.isEmpty ? 0 : Double(owner.count) / Double(calls.count))])
        ])
    }
    static func markdown(_ report: MemoryJSON) -> String {
        var lines = ["# Project Memory pilot report", "", "Window: \(Int(report["days"]?.number ?? 14)) days.",
            "Today’s settings cover \(Int(report["reach"]?["reached"]?.number ?? 0)) of \(Int(report["reach"]?["total"]?.number ?? 0)) recent ordinary sessions; tools were seen in \(Int(report["reach"]?["tools_seen"]?.number ?? 0)).", "",
            "Sessions starting within 72 hours of earlier work here: \(Int(report["continuity"]?["eligible_sessions"]?.number ?? 0)).",
            "Those sessions calling pickup: \(Int(report["continuity"]?["called_pickup"]?.number ?? 0)).", "",
            "| Project | Ordinary sessions | With tools | Recalls | Helped labels | Review minutes |", "| --- | ---: | ---: | ---: | ---: | ---: |"]
        for project in report["projects"]?.array ?? [] {
            lines.append("| \(project["name"]?.string ?? "") | \(Int(project["ordinary_sessions"]?.number ?? 0)) | \(Int(project["tools_seen"]?.number ?? 0)) | \(Int(project["ordinary_recalls"]?.number ?? 0)) | \(Int(project["labels"]?["helped"]?.number ?? 0)) | \(String(format: "%.1f", (project["owner_review_seconds"]?.number ?? 0) / 60)) |")
        }
        let unavailable = (report["projects"]?.array ?? []).filter { $0["engine_status"] == .string("unavailable") }
        if !unavailable.isEmpty {
            lines += ["", "Engine evidence unavailable for: " + unavailable.map { $0["name"]?.string ?? "" }.joined(separator: ", ")
                + ". Their session counts remain visible; engine counts and comparisons are unknown."]
        }
        lines += ["", "Read the record counts 7 and 14 days after activation. Labels are optional; no label-based sample gate remains."]
        lines += ["", "Counts show activity. Owner labels judge relevance. Unknown host and outcome records remain separate; engine/session discrepancies are retained in JSON.",
            "Startup timing, where available, covers the initialize message and excludes process launch. End-to-end timings are measured separately by the qualification scripts.", ""]
        return lines.joined(separator: "\n")
    }
}
extension ProjectMemoryClient {
    func pilotReport(records: [SessionRecord], days: Int, now: Date = Date(), availability: [String: MemoryJSON] = [:]) async throws -> MemoryJSON {
        let labels = try await MemoryLabelsStore.shared.load()
        let reach = try reach(records: records, days: days, labels: labels, now: now)
        let since = now.addingTimeInterval(-Double(days) * 86400)
        let projects = try recoveryProjects().filter(\.enabled)
        let scopes = try sessionScopes(records: records)
        let pickupSources = MemoryPickups.sources(records, scopes: scopes, labels: labels)
        let picked = MemoryReach.ordinary(records, labels: labels, since: since).filter { pickupSources[$0.id] != nil }
        var values: [MemoryJSON] = [], delivered = 0, projectCount = 0, lex2 = 0, labelCount = 0
        for project in projects {
            let selected = records.filter { scopes[$0.projectPath]?.projectID == project.id && ($0.startedAt ?? .distantPast) >= since }
            var check: MemoryCrossCheck?, snapshot: ProjectMemorySnapshot?, usage: MemoryJSON?, engineError: String?
            do {
                let state = try self.snapshot(path: project.root)
                let counts = try manager().usage(project.id, since: since.timeIntervalSince1970)
                let crossCheck = try self.crossCheck(path: project.root, sessions: selected, since: since)
                snapshot = state; usage = counts; check = crossCheck
            } catch {
                // A moved/unmounted store must not suppress evidence for other projects.
                // Only an error code is exported, never diagnostic or knowledge text.
                engineError = (error as? ProjectMemoryFailure)?.code ?? (error as? MemoryAPIError)?.code ?? "unavailable"
            }
            let corrected = selected.map { record -> SessionRecord in
                var result = record
                result.memoryCalls = (record.memoryCalls ?? []).map { check?.corrected[record.id + "|" + $0.id] ?? $0 }
                return result
            }
            let ordinary = MemoryReach.ordinary(corrected, labels: labels, since: since)
            let withTools = ordinary.filter { $0.memoryDelivery?.toolsListed == true }.count
            delivered += withTools; if withTools > 0 { projectCount += 1 }
            let calls = ordinary.flatMap { session in (session.memoryCalls ?? []).filter { $0.tool == "recall" }.map { (session, $0) } }
            let keys = Set(calls.map { MemoryLabels.key($0.0, $0.1) })
            let ownerLabels = labels.labels.filter { keys.contains($0.key) }.values
            labelCount += ownerLabels.count
            lex2 += calls.filter { $0.1.ranker == "lex2" }.count
            let rows = MemoryHostActivity.build(corrected, labels: labels, since: since, pickupSources: pickupSources)
            let states: [MemoryDeliveryStatus] = snapshot.map { snapshot in
                let eligible = corrected.filter { ($0.startedAt?.timeIntervalSince1970 ?? 0) >= (snapshot.deliverySince[$0.agent.rawValue] ?? 0) }
                return MemoryDeliveryStatus.build(eligible, since: .distantPast, surfaces: Array(Set(corrected.compactMap(\.hostSurface))))
            } ?? []
            let switches = MemoryReach.adjacentSwitchCounts(ordinary)
            let switchesBySurface = MemoryReach.adjacentSwitchesWithinDayBySurface(ordinary)
            let byRanker = Dictionary(grouping: calls, by: { $0.1.ranker ?? "unmeasured" }).mapValues { MemoryPilotReport.recalls($0, labels: labels) }
            let bySurface = rows.map { row -> MemoryJSON in
                var value = MemoryPilotReport.activity(row).object!
                let visible = corrected.filter { ($0.hostSurface ?? .unknown) == row.surface && !$0.isSubagent && !labels.excluded.contains($0.id) }
                let hostCalls = visible.flatMap { session in (session.memoryCalls ?? []).filter { $0.tool == "recall" }.map { (session, $0) } }
                value["recall_activity"] = MemoryPilotReport.recalls(hostCalls, labels: labels)
                value["by_ranker"] = .object(Dictionary(grouping: hostCalls, by: { $0.1.ranker ?? "unmeasured" }).mapValues { MemoryPilotReport.recalls($0, labels: labels) })
                value["switches_within_day"] = .number(Double(switchesBySurface[row.surface] ?? 0))
                value["reexplained"] = .number(Double(visible.filter { labels.pickupMarks[$0.id] == "reexplained" }.count))
                return .object(value)
            }
            var saves: [String: MemoryJSON] = [:]
            let sessionsByAgent: [AgentKind: [SessionRecord]] = Dictionary(grouping: ordinary, by: \.agent)
            for (agent, agentSessions) in sessionsByAgent {
                let agentCalls: [MemoryCall] = agentSessions.flatMap { $0.memoryCalls ?? [] }
                let savedCalls: [MemoryCall] = agentCalls.filter { $0.tool == "remember" && $0.outcome == "saved" }
                saves[agent.rawValue] = MemoryJSON.number(Double(savedCalls.count))
            }
            var labelCounts: [String: MemoryJSON] = [:]
            labelCounts["total"] = .number(Double(ownerLabels.count))
            labelCounts["recalls"] = .number(Double(calls.count))
            labelCounts["helped"] = .number(Double(ownerLabels.filter { $0.value == "helped" }.count))
            labelCounts["not_relevant"] = .number(Double(ownerLabels.filter { $0.value == "notRelevant" }.count))
            labelCounts["missed"] = .number(Double(ownerLabels.filter { $0.value == "missed" }.count))
            labelCounts["share_labelled"] = .number(calls.isEmpty ? 0 : Double(ownerLabels.count) / Double(calls.count))
            let delivery: [MemoryJSON] = states.map { state in
                .object(["surface": .string(state.surface.rawValue), "state": .string(state.state.rawValue),
                    "session": state.sessionID.map(MemoryJSON.string) ?? .null,
                    "at": state.at.map { .number($0.timeIntervalSince1970) } ?? .null])
            }
            let reviewSeconds = labels.reviews.filter { $0.project == project.id && $0.at >= since }.reduce(0.0) { $0 + $1.seconds }
            let disagreement: MemoryJSON = check.map { check in .object(["engine": .number(Double(check.engine)), "session_records": .number(Double(check.sessions)),
                "unmatched_engine": .number(Double(check.unmatchedEngine)), "unmatched_sessions": .number(Double(check.unmatchedSessions)), "probes": .number(Double(check.probes))]) } ?? .null
            var value: [String: MemoryJSON] = [:]
            value["name"] = .string(URL(fileURLWithPath: project.root).lastPathComponent)
            value["project_id"] = .string(project.id)
            value["ordinary_sessions"] = .number(Double(ordinary.count))
            value["tools_seen"] = .number(Double(withTools))
            value["ordinary_recalls"] = .number(Double(calls.count))
            value["by_surface"] = .array(bySurface)
            value["by_script"] = MemoryHostActivity.total(rows.filter { $0.surface.ordinary }).scriptCounts
            value["by_ranker"] = .object(byRanker)
            value["saves_by_agent"] = .object(saves)
            value["labels"] = .object(labelCounts)
            let projectPickups = ordinary.filter { pickupSources[$0.id] != nil }
            value["pickups"] = .number(Double(projectPickups.count))
            value["switches_adjacent"] = .number(Double(switches.all))
            value["switches"] = .number(Double(switches.all))
            value["switches_within_day"] = .number(Double(switches.withinDay))
            value["reexplained"] = .number(Double(ordinary.filter { labels.pickupMarks[$0.id] == "reexplained" }.count))
            value["delivery"] = .array(delivery)
            value["owner_review_seconds"] = .number(reviewSeconds)
            value["engine"] = usage.map(MemoryPilotReport.engineCounts) ?? .null
            value["engine_status"] = .string(engineError == nil ? "available" : "unavailable")
            value["engine_error"] = engineError.map(MemoryJSON.string) ?? .null
            value["disagreements"] = disagreement
            values.append(.object(value))
        }
        func pickupMarks(_ sessions: [SessionRecord]) -> MemoryJSON {
            let reexplained = sessions.filter { labels.pickupMarks[$0.id] == "reexplained" }.count
            let clean = sessions.filter { labels.pickupMarks[$0.id] == "clean" }.count
            return .object(["reexplained": .number(Double(reexplained)), "clean": .number(Double(clean))])
        }
        let hosts = MemoryHostActivity.build(records, labels: labels, since: since, pickupSources: pickupSources)
        let byHost = hosts.filter { $0.surface.ordinary }.map { row -> MemoryJSON in
            var value = MemoryPilotReport.activity(row).object!
            value["marks"] = pickupMarks(picked.filter { $0.hostSurface == row.surface })
            return .object(value)
        }
        let byAgent = Dictionary(grouping: picked, by: { $0.agent.rawValue }).mapValues { MemoryJSON.number(Double($0.count)) }
        let groups = Dictionary(grouping: picked, by: { scopes[$0.projectPath]?.groupPath ?? $0.projectPath })
        let byProject = groups.sorted { $0.key < $1.key }.map { path, rows -> MemoryJSON in
            .object(["id": .string(DoctorEngine.stableID(path)), "name": .string(URL(fileURLWithPath: path).lastPathComponent),
                     "count": .number(Double(rows.count))])
        }
        let pickups: MemoryJSON = .object([
            "total": .number(Double(picked.count)), "by_host": .array(byHost), "by_agent": .object(byAgent),
            "by_project": .array(byProject), "marks": pickupMarks(picked),
            "opening_prompt": MemoryPickups.openingCounts(records, scopes: scopes, labels: labels, since: since)
        ])
        var report: [String: MemoryJSON] = ["format": .number(1), "generated_at": .number(now.timeIntervalSince1970), "since": .number(since.timeIntervalSince1970), "days": .number(Double(days)),
            "reach": .object(["total": .number(Double(reach.total)), "reached": .number(Double(reach.reached)), "tools_seen": .number(Double(reach.toolsSeen))]),
            "pickups": pickups,
            "projects": .array(values), "thresholds": .array([]),
            "continuity": MemoryPickups.continuityCounts(records, scopes: scopes, labels: labels, since: since),
            "work_notes": (try? globalWorkNotesStatus()) ?? .null,
            "followup": NotFollowedUp.activity(records, scopes: scopes, labels: labels, since: since, now: now)]
        report.merge(["closed_intervals": .number(0), "closed_seconds": .number(0),
                      "turn_ends_while_closed": .number(0), "notice_permission": .string("unknown")]) { _, new in new }
        report.merge(availability) { _, new in new }
        if let continuation = try? await continuationCounts(since: since, until: now) {
            report.merge(continuation) { _, new in new }
        } else {
            report["continue_launches"] = .null
            report["continue_launches_read"] = .null
        }
        return .object(report)
    }
    func exportPilotReport(records: [SessionRecord], days: Int, destination: URL, availability: [String: MemoryJSON] = [:]) async throws {
        let report = try await pilotReport(records: records, days: days, availability: availability)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let paths = MemoryPilotReport.destinations(destination)
        try encoder.encode(report).write(to: paths.json, options: .atomic)
        try MemoryPilotReport.markdown(report).write(to: paths.markdown, atomically: true, encoding: .utf8)
    }
}
