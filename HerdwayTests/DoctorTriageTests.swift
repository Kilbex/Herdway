import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct DoctorTriageTests {
    private func finding(_ id: String, severity: FindingSeverity = .medium,
                         category: FindingCategory = .config, fixes: [FixAction] = [],
                         limitation: FindingLimitation? = nil) -> DoctorFinding {
        DoctorFinding(id: id, severity: severity, category: category, agent: nil, title: id,
                      detail: "Fixture evidence", evidence: [], paths: [], fixes: fixes,
                      reclaimBytes: nil, limitation: limitation)
    }

    @Test func openingEvidenceAndCopyingCommandsAreNotRepairs() {
        let actions: [FixKind] = [.reveal(path: "/fixture"), .openInEditor(path: "/fixture"),
                                  .copyCommand(command: "chmod +x fixture"), .openURL(url: "https://example.com")]
        for action in actions {
            #expect(finding("review", fixes: [FixAction(label: "Fix this", kind: action)]).disposition == .review)
        }
    }

    @Test func actualChangesRemainDiscoverableRegardlessOfTheirLabelOrRisk() {
        let actions: [FixKind] = [
            .trash(path: "/fixture"), .trashMany(paths: ["/fixture"]),
            .claudeSetting(file: "/fixture", key: "key", jsonValue: "true"),
            .claudeSkillOverride(name: "fixture", mode: "off"),
            .claudePluginEnabled(identifier: "fixture", enabled: false),
            .claudeMCPDisabled(settingsFile: "/fixture", key: "disabledMcpServers", name: "fixture", disabled: true),
            .codexMCPEnabled(name: "fixture", enabled: false), .codexSkillEnabled(path: "/fixture", enabled: false),
            .codexSetKey(table: "fixture", key: "enabled", literal: "false"),
            .terminateProcess(pid: 1, command: "fixture"), .terminateProcesses(pids: [1], commands: ["fixture"]),
            .writeFile(path: "/fixture", contents: "example")
        ]
        for action in actions {
            #expect(finding("change", fixes: [FixAction(label: "Inspect", kind: action)]).disposition == .changes)
        }
    }

    @Test func urgencyWinsAcrossCategoriesAndActionTypes() {
        let rows = [
            finding("a-context", severity: .low, category: .context),
            finding("z-security", severity: .high, category: .security),
            finding("b-disk", severity: .medium, category: .disk, fixes: [FixAction(label: "Trash", kind: .trash(path: "/fixture"))]),
            finding("quota", severity: .critical, limitation: .vendorQuota)
        ]
        #expect(DoctorTriage.ranked(rows).map(\.id) == ["quota", "z-security", "b-disk", "a-context"])
        #expect(DoctorTriage.next(in: rows)?.id == "z-security")
    }

    @Test func explicitLimitsDoNotOfferFakeNextSteps() {
        let rows = [finding("quota", severity: .high, limitation: .vendorQuota),
                    finding("history", fixes: [FixAction(label: "Open", kind: .openInEditor(path: "/fixture"))], limitation: .deletedHistory),
                    finding("reads", limitation: .contextJudgment)]
        #expect(rows.allSatisfy { $0.disposition == .information })
        #expect(DoctorTriage.next(in: rows) == nil)
        // An unknown diagnostic still needs review; absence of a button does not mean it is unsolvable.
        #expect(finding("new-diagnostic").disposition == .review)
    }

    @Test func aLocalMitigationIsNotHiddenByAnUnderlyingLimit() {
        let row = finding("limit-with-mitigation", fixes: [FixAction(label: "Change retention", kind: .writeFile(path: "/fixture", contents: ""))], limitation: .deletedHistory)
        #expect(row.disposition == .changes)
        #expect(row.limitation == .deletedHistory)
    }

    @Test func filtersPartitionWithoutLosingFindingsAndTiesAreStable() {
        let rows = [finding("z"), finding("a"), finding("limit", limitation: .vendorQuota),
                    finding("change", fixes: [FixAction(label: "Disable", kind: .codexMCPEnabled(name: "x", enabled: false))])]
        #expect(FindingDisposition.allCases.reduce(0) { $0 + DoctorTriage.count($1, in: rows) } == rows.count)
        #expect(DoctorTriage.ranked(rows).map(\.id) == ["change", "a", "z", "limit"])
        #expect(DoctorTriage.ranked(Array(rows.reversed())) == DoctorTriage.ranked(rows))
        #expect(DoctorTriage.next(in: []) == nil)
    }

    @Test func previouslyEncodedFindingsStillDecode() throws {
        let data = try JSONEncoder().encode(finding("old"))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "limitation")
        let decoded = try JSONDecoder().decode(DoctorFinding.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.disposition == .review)
        let known = finding("new", limitation: .vendorQuota)
        #expect(try JSONDecoder().decode(DoctorFinding.self, from: JSONEncoder().encode(known)) == known)
    }

    @Test func spendControlIsVisibleEvenBelowTheUsageThreshold() throws {
        let now = Date()
        var window = try #require(QuotaFixtures.codexWindow(at: now, usedPercent: 12,
                                                          resetsAt: now.addingTimeInterval(3600)))
        window.spendControlReached = true
        window.limitName = "Spark"
        func findings(_ window: QuotaWindow) -> [DoctorFinding] {
            DoctorEngine.quotaFindings(QuotaSnapshot(windows: [window]), sessions: SessionIndex())
        }
        let finding = try #require(findings(window).first)
        #expect(finding.severity == .high)
        #expect(finding.title.contains("Spark"))
        #expect(finding.title.contains("spend control reached"))
        window.vendorSeverity = "critical"
        #expect(findings(window).first?.severity == .critical)
        window.usedPercent = -1
        #expect(findings(window).isEmpty)
    }

    @Test func quotaDiagnosticCarriesTheBoundaryFromItsSource() async throws {
        let now = Date()
        let window = try #require(QuotaFixtures.codexWindow(at: now, usedPercent: 95,
                                                          resetsAt: now.addingTimeInterval(3600)))
        var quota = QuotaSnapshot()
        quota.windows = [window]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(),
                                                     forecasts: [:], bench: [:], disk: DiskReport(),
                                                     quota: quota, environment: [:])
        let diagnostic = try #require(findings.first { $0.id == "quota.\(window.id)" })
        #expect(diagnostic.disposition == .information)
        #expect(diagnostic.limitation == .vendorQuota)
        #expect(diagnostic.fixes.isEmpty)
    }
}
