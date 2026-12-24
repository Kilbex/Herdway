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

    @Test func findingReviewStorePreservesFileOnSkippedLoadAndFailedSetAside() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let reviewA = FindingReview(severity: .high, reviewedAt: t0)
        let reviewB = FindingReview(severity: .medium, reviewedAt: t0.addingTimeInterval(60))
        let reviewC = FindingReview(severity: .low, reviewedAt: t0.addingTimeInterval(120))

        // 1. A `.skipped` read leaves the healthy reviews file intact and merges once readable again.
        let skipDir = TestSandbox.tempDirectory("reviews-skipped")
        let skipFile = skipDir.appending(path: "finding-reviews-v1.json")
        await FindingReviewStore(file: skipFile).save(["existing.a": reviewA])

        final class SkipGate: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            var skip: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let gate = SkipGate()
        let store = FindingReviewStore(file: skipFile, reader: { url in
            if gate.skip {
                return (nil, GuardedIO.Attempt(path: url.path, seconds: 0, outcome: .skipped(reason: "timeout budget exhausted")))
            }
            return GuardedIO.readData(url, budgeted: false)
        })

        #expect(await store.load().isEmpty)
        #expect(FileManager.default.fileExists(atPath: skipFile.path))
        let asideAfterSkip = try FileManager.default.contentsOfDirectory(atPath: skipDir.path)
            .filter { $0.hasPrefix("finding-reviews-v1.unreadable-") }
        #expect(asideAfterSkip.isEmpty)

        // While reads remain skipped, save refuses to overwrite the healthy file on disk.
        await store.save(["new.b": reviewB])
        #expect(await FindingReviewStore(file: skipFile).load().keys.sorted() == ["existing.a"])

        // Once reads succeed, saves preserve unloaded prior reviews across repeated updates.
        gate.skip = false
        await store.save(["new.b": reviewB])
        #expect(await FindingReviewStore(file: skipFile).load().keys.sorted() == ["existing.a", "new.b"])
        await store.save(["new.b": reviewB, "new.c": reviewC])
        #expect(await FindingReviewStore(file: skipFile).load().keys.sorted() == ["existing.a", "new.b", "new.c"])
        await store.save(["new.c": reviewC])
        #expect(await store.load().keys.sorted() == ["existing.a", "new.c"])

        // 2. When `setAside()` fails on load, a later `save()` retries `setAside()` before writing.
        let lockedDir = TestSandbox.tempDirectory("reviews-locked-dir")
        let lockedFile = lockedDir.appending(path: "finding-reviews-v1.json")
        let corruptPayload = Data("not-valid-json".utf8)
        try corruptPayload.write(to: lockedFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }

        let lockedStore = FindingReviewStore(file: lockedFile)
        #expect(await lockedStore.load().isEmpty)
        #expect(FileManager.default.fileExists(atPath: lockedFile.path))
        let asideWhileLocked = try FileManager.default.contentsOfDirectory(atPath: lockedDir.path)
            .filter { $0.hasPrefix("finding-reviews-v1.unreadable-") }
        #expect(asideWhileLocked.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
        await lockedStore.save(["recovered": reviewA])
        let asideAfterSave = try FileManager.default.contentsOfDirectory(atPath: lockedDir.path)
            .filter { $0.hasPrefix("finding-reviews-v1.unreadable-") }
        #expect(asideAfterSave.count == 1)
        if let name = asideAfterSave.first {
            #expect(try Data(contentsOf: lockedDir.appending(path: name)) == corruptPayload)
        }
        #expect(await lockedStore.load().keys.sorted() == ["recovered"])
    }

    @Test func divergedAndDuplicateSkillFixesUseDistinctLabelsAndOpenSkillFiles() async throws {
        func skill(name: String, folder: String, hash: String) -> SkillRecord {
            SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude, .codex], projectPath: nil, pluginId: nil,
                        name: name, directoryName: name, description: "Fixture skill", whenToUse: nil,
                        path: folder, skillFilePath: "\(folder)/SKILL.md",
                        directoryBytes: 0, fileCount: 1, skillFileBytes: 10, bodyTokensEstimate: 5,
                        descriptionTokensEstimate: 5, frontmatter: [:], disableModelInvocation: false,
                        userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                        scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil,
                        isGitRepo: false, gitRemote: nil, hasHashManifest: false, contentHash: hash,
                        modified: nil, usageCount: 0, lastUsed: nil, enabledState: .enabled,
                        issues: [], security: SecuritySummary(), frontmatterError: nil)
        }
        var inv = Inventory()
        inv.skills = [
            skill(name: "deploy", folder: "/Users/fixture/.claude/skills/deploy", hash: "hash-a"),
            skill(name: "deploy", folder: "/Users/fixture/.codex/skills/deploy", hash: "hash-b"),
            skill(name: "lint", folder: "/Users/fixture/.claude/skills/lint", hash: "same"),
            skill(name: "lint", folder: "/Users/fixture/.codex/skills/lint", hash: "same"),
        ]
        let findings = await DoctorEngine().diagnose(
            inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(),
            environment: [:], autoBench: false
        )

        let diverged = try #require(findings.first { $0.id == "skill.diverged.deploy" })
        #expect(diverged.paths == ["/Users/fixture/.claude/skills/deploy", "/Users/fixture/.codex/skills/deploy"])
        #expect(diverged.fixes.count == 2)
        #expect(Set(diverged.fixes.map(\.label)).count == 2)
        #expect(diverged.fixes.map(\.kind) == [
            .openInEditor(path: "/Users/fixture/.claude/skills/deploy/SKILL.md"),
            .openInEditor(path: "/Users/fixture/.codex/skills/deploy/SKILL.md"),
        ])
        #expect(diverged.fixes.allSatisfy { $0.label.hasPrefix("Open ") && $0.label.hasSuffix("/SKILL.md") })

        let dup = try #require(findings.first { $0.id == "skill.dup.lint" })
        #expect(dup.paths == ["/Users/fixture/.claude/skills/lint", "/Users/fixture/.codex/skills/lint"])
        #expect(dup.fixes.count == 2)
        #expect(Set(dup.fixes.map(\.label)).count == 2)
        #expect(dup.fixes.map(\.kind) == [
            .reveal(path: "/Users/fixture/.claude/skills/lint"),
            .reveal(path: "/Users/fixture/.codex/skills/lint"),
        ])
        #expect(dup.fixes.allSatisfy { $0.label.hasPrefix("Reveal ") })
    }
}
