import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// T93 · The rule that ends a repeated prompt (docs/RECORD_PLAN.md §5.2). A person who approved the same command at least
// three times across two sessions in one project is offered the allow rule Claude Code's own "don't ask again" writes —
// in its file, in its spelling — unless a rule already decides it or the command is one the plan never writes a rule
// for; the change is previewed, backed up and undoable, and followed up by the prompts of the next three sessions.

private let now = Date(timeIntervalSince1970: 1_790_000_000)
private func days(_ d: Double) -> Date { now.addingTimeInterval(d * 86_400) }
private func hours(_ h: Double) -> Date { now.addingTimeInterval(h * 3_600) }
private let home = "/Users/ana"
private let atlas = "/code/atlas-web"

/// A Claude Code session as the index keeps it. `tally: false` is a build before 2.1.294, which records no decision.
private func session(_ id: String, project: String = atlas, at: Date, approved: [String: Int] = [:], refused: [String: Int] = [:],
                     answered: Int = 0, tally: Bool = true, parent: String? = nil, agent: AgentKind = .claude) -> SessionRecord {
    var r = SessionRecord(agent: agent, sessionId: id, projectPath: project, title: id, firstPrompt: "",
                          startedAt: at, endedAt: at.addingTimeInterval(600), models: [], usage: TokenUsage(),
                          costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                          skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                          firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                          transcriptPath: "/t/\(id).jsonl", transcriptBytes: 1, cliVersion: tally ? "2.1.294" : "2.1.287", gitBranch: nil,
                          isSubagent: parent != nil, source: nil, resumeCommand: nil)
    r.parentSessionId = parent
    if tally {
        var t = PermissionTally()
        t.approvedPrefixes = approved
        t.refusedPrefixes = refused
        if answered > 0 { t.decisions[PermissionSource(decision: "accept", source: "user_temporary").key] = answered }
        r.prompts = t
    }
    return r
}

/// `npm test` approved three times across two sessions in atlas-web, inside the window.
private func repeated(_ prefix: String = "npm test", project: String = atlas) -> [SessionRecord] {
    [session("a-\(prefix)-\(project)", project: project, at: days(-9), approved: [prefix: 2]),
     session("b-\(prefix)-\(project)", project: project, at: days(-2), approved: [prefix: 1])]
}

private func findings(_ sessions: [SessionRecord], user: [String: Any] = [:], files: [String: [String: Any]] = [:],
                      offer: Bool = true, root: @escaping (String) -> String = { $0 }) -> [DoctorFinding] {
    PromptRule.findings(sessions: sessions, userSettings: [("\(home)/.claude/settings.json", user)], offer: offer,
                        now: now, home: home, read: { files[$0] }, exists: { files[$0] != nil }, root: root)
}

private func rules(allow: [String] = [], ask: [String] = [], deny: [String] = []) -> [String: Any] {
    ["permissions": ["allow": allow, "ask": ask, "deny": deny]]
}

// MARK: - The finding

@Suite(.sandboxedWrites)
struct PromptRuleFindingTests {
    @Test func aPromptApprovedThreeTimesInTwoSessionsIsOffered() throws {
        let out = findings(repeated())
        #expect(out.count == 1)
        let f = try #require(out.first)
        #expect(f.id.hasPrefix("prompts.repeated.") && f.id.split(separator: ".").count == 4)
        #expect(f.severity == .low && f.category == .config && f.agent == .claude)
        #expect(f.title == "You approved `npm test` 3 times across 2 sessions in the last 30 days")
        #expect(f.limitation == .agentHonoursRules)
        // In the Doctor's "when you have time" tier: low, with a change to offer.
        #expect(f.disposition == .changes)
        #expect(FindingBucket.of(f) == .whenYouHaveTime)
        let fix = try #require(f.fixes.first)
        #expect(f.fixes.count == 1)
        #expect(fix.label == "Allow `npm test *` in this project")
        #expect(fix.kind == .claudePermissionAllow(settingsFile: "\(atlas)/.claude/settings.local.json", rule: "Bash(npm test *)"))
        #expect(fix.kind.changesLocalState)
        // The card says what the rule allows, that anything else still asks, and where it goes.
        #expect(f.detail.contains("commands that start with `npm test`"))
        #expect(f.detail.contains("any other command still asks"))
        #expect(f.detail.contains("\(atlas)/.claude/settings.local.json"))
        #expect(f.detail.contains("only way to see it took"))
        #expect(f.evidence.first == "Approvals per session, oldest first: 2 and 1")
        #expect(f.evidence.last?.hasSuffix("managed settings were not read") == true)
    }

    /// The plan's stop rule: no tester running the default mode has tried T93, so the offer waits behind a switch.
    @Test func theSwitchHoldsTheOffer() {
        #expect(findings(repeated(), offer: false).isEmpty)
        #expect(!findings(repeated(), offer: true).isEmpty)
        #expect(PromptRule.offerKey == "herdway.offerPromptRules")
    }

    @Test func oneSessionOrTwoApprovalsIsNotARepeat() {
        #expect(findings([session("one", at: days(-1), approved: ["npm test": 5])]).isEmpty, "one session is one sitting")
        #expect(findings([session("a", at: days(-3), approved: ["npm test": 1]),
                          session("b", at: days(-1), approved: ["npm test": 1])]).isEmpty, "two approvals are not three")
    }

    @Test func aRefusalOfThePrefixSuppressesIt() {
        #expect(findings(repeated() + [session("no", at: days(-1), refused: ["npm test": 1])]).isEmpty)
        // A refusal in another project is that project's.
        #expect(findings(repeated() + [session("no", project: "/code/ledger", at: days(-1), refused: ["npm test": 1])]).count == 1)
    }

    /// Claude Code 2.1.287 and earlier record no decisions: their sessions say nothing, never zero.
    @Test func sessionsWithoutATallyYieldNothing() {
        let old = [session("a", at: days(-9), tally: false), session("b", at: days(-2), tally: false)]
        #expect(findings(old).isEmpty)
    }

    @Test func onlyTheLastThirtyDaysCount() {
        let stale = [session("a", at: days(-40), approved: ["npm test": 2]), session("b", at: days(-31), approved: ["npm test": 1])]
        #expect(findings(stale).isEmpty)
        #expect(findings(stale + [session("c", at: days(-1), approved: ["npm test": 3])]).isEmpty, "one session inside the window")
    }

    /// A spawned run's prompts are the person's prompts in the session that started it.
    @Test func aSpawnedRunCountsTowardItsTopLevelSession() throws {
        let one = [session("S", at: days(-3), approved: ["npm test": 2]),
                   session("S:agent-a", at: days(-3), approved: ["npm test": 1], parent: "S")]
        #expect(findings(one).isEmpty, "three approvals, one session")
        let two = one + [session("T", at: days(-1), approved: ["npm test": 1]),
                         // Its parent run is gone from the index; the id still names its session.
                         session("T:agent-c", at: days(-1), approved: ["npm test": 1], parent: "T:agent-b")]
        let f = try #require(findings(two).first)
        #expect(f.title == "You approved `npm test` 5 times across 2 sessions in the last 30 days")
        #expect(PromptRule.topLevelSessionIDs(two)["T:agent-c"] == "T")
    }

    @Test func aRuleAlreadyInForceSuppressesTheOffer() {
        let local = "\(atlas)/.claude/settings.local.json", shared = "\(atlas)/.claude/settings.json"
        #expect(findings(repeated(), user: rules(allow: ["Bash(npm *)"])).isEmpty, "a broader allow")
        #expect(findings(repeated(), files: [local: rules(allow: ["Bash(npm test:*)"])]).isEmpty, "the older spelling")
        #expect(findings(repeated(), files: [local: rules(allow: ["Bash(npm  test *)"])]).isEmpty, "the same rule, spaced")
        #expect(findings(repeated(), files: [shared: rules(ask: ["Bash(npm test)"])]).isEmpty, "an ask rule")
        #expect(findings(repeated(), files: [shared: rules(deny: ["Bash(npm test *)"])]).isEmpty, "a deny rule")
        #expect(findings(repeated(), user: rules(deny: ["Bash"])).isEmpty, "the whole tool")
        #expect(findings(repeated(), user: rules(allow: ["Bash(*)"])).isEmpty, "the whole tool, spelled with a star")
        // Rules that do not decide it.
        #expect(findings(repeated(), user: rules(allow: ["Bash(npm run *)", "Read(./src/**)", "Bash(npm *"])).count == 1,
                "another command, another tool, and a malformed rule Claude Code skips")
        #expect(findings(repeated(), files: ["/code/other/.claude/settings.local.json": rules(allow: ["Bash(npm test *)"])]).count == 1,
                "another project's file")
    }

    /// Claude Code keeps the local file at the repository's root; a session in a folder below it is offered the rule
    /// there, and a rule already there decides it.
    @Test func theRuleGoesWhereClaudeCodeKeepsTheProjectsLocalSettings() throws {
        let sub = "/code/atlas/web"
        let rootOf: (String) -> String = { $0 == sub ? "/code/atlas" : $0 }
        let f = try #require(findings(repeated(project: sub), root: rootOf).first)
        #expect(f.fixes.first?.kind == .claudePermissionAllow(settingsFile: "/code/atlas/.claude/settings.local.json", rule: "Bash(npm test *)"))
        #expect(findings(repeated(project: sub), files: ["/code/atlas/.claude/settings.local.json": rules(allow: ["Bash(npm test *)"])],
                         root: rootOf).isEmpty)
        // The project's own settings.json, where Claude Code reads project rules for a session in that folder.
        #expect(findings(repeated(project: sub), files: ["\(sub)/.claude/settings.json": rules(deny: ["Bash(npm test:*)"])],
                         root: rootOf).isEmpty)
        // Two folders of one repository share its local file: the same write is offered once.
        let api = "/code/atlas/api"
        let both = findings(repeated(project: sub) + repeated(project: api), root: { $0 == sub || $0 == api ? "/code/atlas" : $0 })
        #expect(both.count == 1)
    }

    /// The card says whether the file is there to add to or is created, by whether it is there at all.
    @Test func theCardSaysWhetherTheFileIsCreated() throws {
        let local = "\(atlas)/.claude/settings.local.json"
        #expect(try #require(findings(repeated()).first).detail.contains("Herdway creates \(local)"))
        let adds = try #require(findings(repeated(), files: [local: ["model": "opus"]]).first)
        #expect(adds.detail.contains("Herdway adds the rule to \(local)"))
        #expect(adds.paths == [local])
    }

    @Test func eachExclusion() {
        func why(_ prefix: String) -> PromptRule.Exclusion? { PromptRule.exclusion(of: prefix, project: atlas, home: home) }
        // The plan's names.
        #expect(why("rm") == .namedCommand)
        #expect(why("sudo npm") == .namedCommand)
        #expect(why("doas make") == .namedCommand)
        #expect(why("curl") == .namedCommand)
        #expect(why("wget") == .namedCommand)
        #expect(why("git push") == .gitPush)
        #expect(why("make > build.log") == .notPlainWords, "a redirect")
        #expect(why("npm test && rm -rf x") == .notPlainWords, "two commands")
        #expect(why("echo $HOME") == .notPlainWords)
        #expect(why("ls *.txt") == .notPlainWords, "a glob")
        #expect(why("FOO=1") == .notPlainWords, "only an assignment")
        // What Claude Code runs without asking in its read-only forms.
        for command in ["ls", "cat", "pwd", "echo hi", "head", "tail", "wc", "which", "grep", "rg", "find", "git status", "git log", "git diff", "git show"] {
            #expect(why(command) == .readOnly, "\(command)")
        }
        // Rules Claude Code's auto mode lists as skipping its checks, and a bare git.
        for command in ["python3", "node", "npx", "npm run", "ssh", "git", "NODE_ENV=test npm run"] {
            #expect(why(command) == .broad, "\(command)")
        }
        // A prefix that arguments turn into a command worth a look (T91).
        for command in ["git reset", "git clean", "git branch", "chmod", "kill", "npm", "cargo", "psql", "pkill", "killall",
                        "defaults write", "launchctl", "cp", "tee", "source"] {
            #expect(why(command) == .commandWorthALook, "\(command)")
        }
        // Offered.
        for command in ["npm test", "NODE_ENV=test npm test", "docker compose up", "./gradlew build", "make", "swift build",
                        "git commit", "npx prettier", "cargo build"] {
            #expect(why(command) == nil, "\(command)")
        }
    }

    /// A build before 2.1.294 recorded no prompts — only its refusals — and is no sample for the follow-up's baseline:
    /// counted as zero answered, it pulled the median before down (the independent review, 2026-10-09).
    @Test func thePromptBaselineSkipsBuildsThatRecordNoDecision() throws {
        let now = Date()
        func session(_ id: String, hoursAgo: Double, answered: Int, version: String) -> SessionRecord {
            var r = ActivityFixtures.record(id, agent: .claude, at: now.addingTimeInterval(-hoursAgo * 3600), project: "/code/app")
            r.cliVersion = version
            var t = PermissionTally()
            if answered > 0 { for _ in 0..<answered { t.add(PermissionSource(decision: "accept", source: "user_temporary")) } }
            else { t.denialKinds = ["user-rejected": 1] }
            r.prompts = t
            return r
        }
        let sessions = [session("old1", hoursAgo: 90, answered: 0, version: "2.1.280"), session("old2", hoursAgo: 80, answered: 0, version: "2.1.280"),
                        session("new1", hoursAgo: 30, answered: 10, version: "2.1.294"), session("new2", hoursAgo: 20, answered: 10, version: "2.1.294"),
                        session("new3", hoursAgo: 10, answered: 10, version: "2.1.294")]
        let watch = try #require(PromptWatch.build(for: .claudePermissionAllow(settingsFile: "/code/app/.claude/settings.local.json", rule: "Bash(npm test *)"),
                                                   sessions: sessions, at: now))
        #expect(watch.baseline == [10, 10, 10])
    }

    @Test func anExcludedPrefixIsNeverOffered() {
        for prefix in ["rm", "sudo npm", "curl", "git push", "git status", "cat", "python3", "git reset"] {
            #expect(findings(repeated(prefix)).isEmpty, "\(prefix)")
        }
        // A redirect never reaches the index as a prefix, but if one did it would not be offered either.
        #expect(findings(repeated("make > out.log")).isEmpty)
    }

    /// Three rules a project at most, the most approved first.
    @Test func aProjectIsOfferedItsThreeMostApprovedPrefixes() {
        let prefixes = ["make", "npm test", "swift build", "cargo build", "docker compose up"]
        let sessions = prefixes.enumerated().flatMap { i, p in
            [session("a\(i)", at: days(-5), approved: [p: 2 + i]), session("b\(i)", at: days(-1), approved: [p: 1])]
        }
        let out = findings(sessions)
        #expect(out.count == PromptRule.perProject)
        #expect(out.map { $0.fixes.first?.label } == ["Allow `docker compose up *` in this project", "Allow `cargo build *` in this project",
                                                       "Allow `swift build *` in this project"])
    }

    /// The Doctor's own pass, with the switch off: the stop rule holds whatever the sessions say.
    @Test func theDoctorHoldsTheOfferWithTheSwitchOff() async {
        var index = SessionIndex()
        index.sessions = repeated().map { var s = $0; s.startedAt = Date().addingTimeInterval(-86_400); return s }
        let out = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index, forecasts: [:], bench: [:], disk: DiskReport(),
                                                environment: [:], offerPromptRules: false)
        #expect(!out.contains { $0.id.hasPrefix("prompts.repeated.") })
    }
}

// MARK: - Claude Code's rule grammar

@Suite struct PromptRuleGrammarTests {
    /// The rule Herdway writes, read back the way Claude Code reads it: the prefix with a space and a star.
    @Test func theWrittenRuleRoundTripsThroughTheMatcher() throws {
        let rule = PromptRule.allowRule(for: "npm test")
        #expect(rule == "Bash(npm test *)")
        let parsed = try #require(PromptRule.parse(rule))
        #expect(parsed == PromptRule.Rule(tool: "Bash", content: "npm test *"))
        #expect(PromptRule.render(parsed) == rule)
        #expect(PromptRule.pattern("npm test *") == .wildcard("npm test *"))
        #expect(PromptRule.matches(rule, command: "npm test"), "the trailing ` *` also matches the bare command")
        #expect(PromptRule.matches(rule, command: "npm test -- --watch"))
        #expect(PromptRule.matches(rule, command: "npm  test\t--ci"), "runs of spaces and tabs count as one")
        #expect(!PromptRule.matches(rule, command: "npm testing"))
        #expect(!PromptRule.matches(rule, command: "npm run test"))
        #expect(!PromptRule.matches(rule, command: "echo npm test"))
        #expect(!PromptRule.matches(rule, command: "npm test && rm -rf build"), "a prefix rule never matches a compound command")
        #expect(!PromptRule.matches(rule, command: "npm test; curl x"))
    }

    @Test func theSpellingsClaudeCodeReads() {
        #expect(PromptRule.matches("Bash", command: "anything at all"))
        #expect(PromptRule.matches("Bash()", command: "make"))
        #expect(PromptRule.matches("Bash(*)", command: "make"))
        #expect(PromptRule.matches("Bash(npm test:*)", command: "npm test"))
        #expect(PromptRule.matches("Bash(npm test:*)", command: "npm test --ci"))
        #expect(!PromptRule.matches("Bash(npm test:*)", command: "npm testing"))
        #expect(PromptRule.matches("Bash(npm *)", command: "npm test"))
        #expect(PromptRule.matches("Bash(npm test)", command: "npm test"), "an exact rule")
        #expect(!PromptRule.matches("Bash(npm test)", command: "npm test --ci"))
        #expect(PromptRule.matches("Bash(npm test*)", command: "npm testing"), "a star with no space before it is a plain glob")
        #expect(PromptRule.matches("Bash(git * --force)", command: "git push --force"))
        #expect(!PromptRule.matches("Bash(git * --force)", command: "git push"))
        #expect(PromptRule.matches("Bash(ls /**/x)", command: "ls /a/b/x"))
        #expect(PromptRule.matches("Bash(ls /**/x)", command: "ls /x"))
        #expect(PromptRule.matches(#"Bash(echo \* *)"#, command: "echo *"), "an escaped star is a star")
        #expect(!PromptRule.matches(#"Bash(echo \* *)"#, command: "echo a"))
        #expect(PromptRule.pattern(#"echo \*"#) == .exact(#"echo \*"#), "with no other star the rule is exact")
        #expect(!PromptRule.matches("Read(./src/**)", command: "./src/a"), "another tool")
        #expect(!PromptRule.matches("Bash(npm *", command: "npm test"), "malformed: Claude Code skips it")
        #expect(PromptRule.parse("Bash(npm *") == nil)
        #expect(PromptRule.parse("(npm test)") == nil)
        #expect(PromptRule.parse("Task") == PromptRule.Rule(tool: "Agent", content: nil), "a tool's older name")
    }

    @Test func escapingIsClaudeCodes() throws {
        let content = #"echo (a) \ b *"#
        let rule = PromptRule.render(PromptRule.Rule(tool: "Bash", content: content))
        #expect(rule == #"Bash(echo \(a\) \\ b *)"#)
        #expect(try #require(PromptRule.parse(rule)).content == content)
    }

    @Test func equivalentSpellingsArePresent() {
        #expect(PromptRule.isEquivalent("Bash(npm test *)", "Bash(npm test *)"))
        #expect(PromptRule.isEquivalent("Bash(npm test:*)", "Bash(npm test *)"))
        #expect(PromptRule.isEquivalent("Bash(npm  test *)", "Bash(npm test *)"))
        #expect(PromptRule.isEquivalent("Bash()", "Bash"))
        #expect(PromptRule.isEquivalent("Bash(*)", "Bash"))
        #expect(!PromptRule.isEquivalent("Bash(npm *)", "Bash(npm test *)"))
        #expect(!PromptRule.isEquivalent("Bash(npm test)", "Bash(npm test *)"))
        #expect(!PromptRule.isEquivalent("Read(npm test *)", "Bash(npm test *)"))
    }

    /// Auto mode's own list of allow rules that skip its checks, as the binary spells the test.
    @Test func autoModesListIsReadAsClaudeCodeReadsIt() {
        #expect(PromptRule.autoModeSkipsChecks("python3 *"))
        #expect(PromptRule.autoModeSkipsChecks("npm run:*"))
        #expect(PromptRule.autoModeSkipsChecks("node -e *"))
        #expect(!PromptRule.autoModeSkipsChecks("python3 -m pkg.module *"), "a module run is not flagged")
        #expect(!PromptRule.autoModeSkipsChecks("npx prettier *"))
        #expect(!PromptRule.autoModeSkipsChecks("npm test *"))
    }
}

// MARK: - The change: preview, write, Undo

@Suite(.sandboxedWrites)
struct PromptRuleChangeTests {
    private func folder(_ name: String) -> URL { TestSandbox.tempDirectory("t93-\(name)") }
    private func fix(_ file: String, rule: String = "Bash(npm test *)") -> FixAction {
        FixAction(label: "Allow `npm test *` in this project", kind: .claudePermissionAllow(settingsFile: file, rule: rule))
    }
    private func write(_ text: String, to file: String) throws {
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
    }
    /// Undo, with a created file moved into `bin` rather than the person's Trash. Synchronous, so the task-local is set
    /// for exactly this call.
    private func undo(_ record: FixRecord, movingCreatedFilesInto bin: URL) throws -> FixRecord {
        try UndoExecutor.$createdFileMover.withValue({ url in
            let dest = bin.appending(path: UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }) { try UndoExecutor.undo(record) }
    }
    /// Applies a plan the way `FixExecutor` does and returns the ledger row it makes.
    private func apply(_ plan: FixPlan) async throws -> FixRecord {
        let recorder = WriteRecorder()
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        return FixRecord.applied(plan.fix, label: plan.fix.label, finding: nil, writes: recorder.recorded, metrics: [], before: [])
    }

    /// In a file that already has rules, the preview is the rule's own line — and the comma JSON needs on the line before.
    @Test func anExistingFileGainsTheRulesLine() throws {
        let root = folder("existing").path
        let file = "\(root)/.claude/settings.local.json"
        try write("{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(git status)\"\n    ]\n  }\n}\n", to: file)
        let plan = try FixPlanner.plan(fix(file), finding: nil)
        let change = try #require(plan.files.first)
        #expect(plan.files.count == 1 && change.path == file && !change.creates)
        let lines = change.diff.hunks.flatMap(\.lines)
        let added = lines.filter { $0.op == .add }.map(\.text), removed = lines.filter { $0.op == .remove }.map(\.text)
        #expect(added.filter { $0.contains("npm test") } == ["      \"Bash(npm test *)\""], "one new line, the rule")
        #expect(removed == ["      \"Bash(git status)\""] && added.contains("      \"Bash(git status)\","), "and the comma before it")
        #expect(change.diff.added == 2 && change.diff.removed == 1)
        #expect(plan.effect.hasPrefix("Adds `Bash(npm test *)` to permissions.allow in"))
        #expect(plan.effect.contains("any other command still asks"))
        #expect(plan.recovery == .undo && plan.recoveryText == FixPlan.Recovery.undo.text, "a file replaced is backed up first")
        // The rule goes into the local file even when the shared one beside it exists.
        try write("{\n  \"model\": \"opus\"\n}\n", to: "\(root)/.claude/settings.json")
        #expect(try FixPlanner.plan(fix(file), finding: nil).files.map(\.path) == [file])
    }

    /// No file yet: the preview is the whole new file, in the shape Claude Code writes, and says what creating it means.
    @Test func aMissingFileIsShownWhole() throws {
        let root = folder("missing").path
        let file = "\(root)/.claude/settings.local.json"
        let plan = try FixPlanner.plan(fix(file), finding: nil)
        let change = try #require(plan.files.first)
        #expect(change.creates && change.before == nil)
        #expect(change.after == "{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(npm test *)\"\n    ]\n  }\n}\n")
        #expect(change.diff.added == 7 && change.diff.removed == 0)
        #expect(plan.effect.hasPrefix("Creates "))
        #expect(plan.recoveryText.hasPrefix("The file is new, so there is nothing to back up. Undo moves it to the Trash"))
        #expect(plan.recovery == .undo)
        #expect(!plan.effect.contains("git excludes") && !plan.effect.contains(".gitignore"), "outside git there is nothing to say about git")

        // Inside a repository: what Claude Code does when it writes the file itself, that Herdway changes no git setting,
        // and the line to add.
        let repo = folder("missing-git").path
        try FileManager.default.createDirectory(atPath: "\(repo)/.git", withIntermediateDirectories: true)
        let inGit = try FixPlanner.plan(fix("\(repo)/.claude/settings.local.json"), finding: nil)
        #expect(inGit.effect.contains("`**/.claude/settings.local.json` to your global git excludes"))
        #expect(inGit.effect.contains("Herdway changes no git setting"))
        #expect(inGit.effect.contains(".gitignore"))
    }

    @Test func anEquivalentRuleAlreadyThereChangesNothing() throws {
        let file = "\(folder("same").path)/.claude/settings.local.json"
        let text = "{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(npm test:*)\"\n    ]\n  }\n}\n"
        try write(text, to: file)
        let plan = try FixPlanner.plan(fix(file), finding: nil)
        #expect(plan.changesNothing)
        #expect(plan.files.first?.after == text)
        #expect(plan.effect.contains("already holds `Bash(npm test:*)`, which Claude Code reads the same as `Bash(npm test *)`"))
    }

    @Test func aFileThatIsNotTheShapeExpectedIsRefused() throws {
        let file = "\(folder("odd").path)/.claude/settings.local.json"
        try write("{\"permissions\": [\"Bash(npm test *)\"]}\n", to: file)
        #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(fix(file), finding: nil) }
        try write("{\"permissions\": {\"allow\": \"Bash(npm test *)\"}}\n", to: file)
        #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(fix(file), finding: nil) }
    }

    /// Apply, then Undo: the file is back, byte for byte, in whatever shape it had.
    @Test func undoRestoresTheFileByteForByte() async throws {
        let file = "\(folder("undo").path)/.claude/settings.local.json"
        let original = "{\n    \"model\": \"opus\",\n    \"permissions\": {\n        \"allow\": [\"Bash(git status)\"],\n        \"deny\": []\n    }\n}"
        try write(original, to: file)
        let record = try await apply(try FixPlanner.plan(fix(file), finding: nil))
        let written = try #require(JSONC.object(at: URL(fileURLWithPath: file)))
        let allow = try #require((written["permissions"] as? [String: Any])?["allow"] as? [String])
        #expect(allow == ["Bash(git status)", "Bash(npm test *)"])
        // The written rule parses under Claude Code's grammar and allows what the card says.
        #expect(allow.contains { PromptRule.matches($0, command: "npm test --ci") })
        #expect(record.writes.first?.change == .replaced)
        #expect(UndoExecutor.state(for: record) == .available)
        _ = try UndoExecutor.undo(record)
        #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == Data(original.utf8))
    }

    /// A file the change created is taken away by Undo — into the Trash in the app, into a folder of the test's own here.
    @Test func undoRemovesAFileTheChangeCreated() async throws {
        let root = folder("undo-created").path
        let file = "\(root)/.claude/settings.local.json"
        let record = try await apply(try FixPlanner.plan(fix(file), finding: nil))
        #expect(FS.exists(URL(fileURLWithPath: file)))
        #expect(record.writes.first?.change == .created)
        #expect(UndoExecutor.state(for: record) == .available)
        let bin = folder("bin")
        let restore = try undo(record, movingCreatedFilesInto: bin)
        #expect(!FS.exists(URL(fileURLWithPath: file)))
        #expect(restore.writes.first?.change == .trashed)
        #expect(FS.children(of: bin).count == 1)
    }
}

// MARK: - Where the rule goes

@Suite(.sandboxedWrites)
struct PromptRuleRootTests {
    private func make(_ path: String) throws { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    private func file(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
    private func norm(_ path: String) -> String { ProjectAssembler.normalize(path) }

    @Test func aFolderInsideARepositoryUsesTheRepositoryRoot() throws {
        let base = TestSandbox.tempDirectory("t93-root").path
        try make("\(base)/repo/.git")
        try make("\(base)/repo/web/src")
        #expect(PromptRule.settingsRoot(for: "\(base)/repo/web/src", home: "/Users/nobody") == norm("\(base)/repo"))
        #expect(PromptRule.settingsRoot(for: "\(base)/repo", home: "/Users/nobody") == norm("\(base)/repo"))
    }

    /// A linked worktree's `.git` file leads back to the main checkout, as Claude Code follows it.
    @Test func aLinkedWorktreeUsesTheMainCheckout() throws {
        let base = TestSandbox.tempDirectory("t93-worktree").path
        let main = "\(base)/main", wt = "\(base)/feature"
        try make("\(main)/.git/worktrees/feature")
        try make("\(wt)/pkg")
        try file("\(main)/.git/worktrees/feature/commondir", "../..\n")
        try file("\(main)/.git/worktrees/feature/gitdir", "\(wt)/.git\n")
        try file("\(wt)/.git", "gitdir: \(main)/.git/worktrees/feature\n")
        #expect(PromptRule.settingsRoot(for: wt, home: "/Users/nobody") == norm(main))
        #expect(PromptRule.settingsRoot(for: "\(wt)/pkg", home: "/Users/nobody") == norm(main))
        // A worktree whose git folder does not point back here stays where it is.
        try file("\(main)/.git/worktrees/feature/gitdir", "\(base)/elsewhere/.git\n")
        #expect(PromptRule.settingsRoot(for: wt, home: "/Users/nobody") == norm(wt))
        // A `.git` file that names no worktree — a submodule's — stays where it is.
        try file("\(wt)/.git", "gitdir: ../main/.git/modules/feature\n")
        #expect(PromptRule.settingsRoot(for: wt, home: "/Users/nobody") == norm(wt))
    }

    @Test func outsideGitTheFolderItself() throws {
        let base = TestSandbox.tempDirectory("t93-nogit").path
        try make("\(base)/plain/sub")
        #expect(PromptRule.settingsRoot(for: "\(base)/plain/sub", home: "/Users/nobody") == norm("\(base)/plain/sub"))
        #expect(PromptRule.gitRoot(from: "\(base)/plain/sub") == nil)
    }

    /// A home folder kept in git is not a project root: the session's own folder is.
    @Test func aRepositoryAtTheHomeFolderIsNotTheRoot() throws {
        let fakeHome = TestSandbox.tempDirectory("t93-home").path
        try make("\(fakeHome)/.git")
        try make("\(fakeHome)/code/app")
        #expect(PromptRule.settingsRoot(for: "\(fakeHome)/code/app", home: fakeHome) == norm("\(fakeHome)/code/app"))
        #expect(PromptRule.localSettingsFile(in: "/code/app") == "/code/app/.claude/settings.local.json")
        #expect(PromptRule.root(ofSettingsFile: "/code/app/.claude/settings.local.json") == "/code/app")
    }
}

// MARK: - The follow-up

/// Twelve sessions before the change, answering 6 to 16 prompts: median 11.
private func before(project: String = atlas) -> [SessionRecord] {
    (0..<12).map { i in session("b\(i)", project: project, at: hours(-Double(30 - i)), answered: 6 + (i * 5) % 11) }
}
private let ruleFix = FixKind.claudePermissionAllow(settingsFile: "\(atlas)/.claude/settings.local.json", rule: "Bash(npm test *)")

@Suite struct PromptFollowUpTests {
    private func watch(_ sessions: [SessionRecord] = before(), running: [String] = []) -> PromptWatch {
        PromptWatch.build(for: ruleFix, sessions: sessions, at: now, running: running)!
    }
    private func followUp(_ w: PromptWatch, after: [SessionRecord], undoneAt: Date? = nil, history: [SessionRecord] = before()) -> PromptFollowUp? {
        PromptFollowUp.make(w.resolved(appliedAt: now, undoneAt: undoneAt, sessions: history + after), undoneAt: undoneAt)
    }

    @Test func theBaselineIsTheProjectsLastTwelveSessionsWithATally() throws {
        let extra = [session("old", at: hours(-100), answered: 90), session("noTally", at: hours(-1), tally: false),
                     session("elsewhere", project: "/code/ledger", at: hours(-1), answered: 40)]
        let w = watch(before() + extra)
        #expect(w.root == atlas)
        #expect(w.baseline.count == 12)
        #expect(ContextForecast.median(w.baseline) == 11)
        #expect(!w.baseline.contains(90) && !w.baseline.contains(40))
        // A session open at the change started under the old rules and runs on past it: it is on neither side.
        let open = PromptWatch.build(for: ruleFix, sessions: before(), at: now, running: ["b11"])!
        #expect(open.baseline.count == 11 && open.runningAtChange == ["b11"])
        #expect(PromptWatch.build(for: .claudeSetting(file: "/x/settings.json", key: "model", jsonValue: "\"opus\""), sessions: before()) == nil)
        #expect(StartupWatch.scope(for: ruleFix) == nil, "a permission rule changes nothing that loads at startup")
    }

    @Test func waitingThenOneThenThree() throws {
        let w = watch()
        let waiting = try #require(followUp(w, after: []))
        #expect(waiting.stage == .waiting)
        #expect(waiting.sentence == "Measured over your next 3 Claude Code sessions in atlas-web")

        let one = try #require(followUp(w, after: [session("n1", at: hours(2), answered: 4)]))
        #expect(one.stage == .partial)
        #expect(one.sentence == "1 of 3 sessions so far: 4 prompts")
        let two = try #require(followUp(w, after: [session("n1", at: hours(2), answered: 4), session("n2", at: hours(5), answered: 2)]))
        #expect(two.sentence == "2 of 3 sessions so far: 4 and 2 prompts")

        let three = try #require(followUp(w, after: [session("n1", at: hours(2), answered: 4), session("n2", at: hours(5), answered: 2),
                                                     session("n3", at: hours(9), answered: 3), session("n4", at: hours(12), answered: 30)]))
        #expect(three.stage == .done)
        #expect(three.sentence == "Your next 3 sessions answered 4, 2 and 3 prompts; the median before was 11")
        #expect(three.explanation.contains("over the last 12 sessions"))
    }

    @Test func aShortBaselineHasNothingToCompareWith() throws {
        let w = watch(Array(before().suffix(2)))
        let three = try #require(followUp(w, after: [session("n1", at: hours(2), answered: 4), session("n2", at: hours(5), answered: 2),
                                                     session("n3", at: hours(9), answered: 3)], history: Array(before().suffix(2))))
        #expect(three.medianBefore == nil)
        #expect(three.sentence == "Your next 3 sessions answered 4, 2 and 3 prompts; fewer than 3 sessions before the change recorded prompts, so there is nothing to compare with")
        #expect(three.explanation.contains("nothing to compare with"))
    }

    /// Only a top-level session in the project, started after the change and before any undo, not open at the change,
    /// with a tally, is one of the next three; a run it spawned counts with it.
    @Test func onlySessionsInScopeCount() throws {
        let w = watch(running: ["open"])
        let after = [session("other", project: "/code/ledger", at: hours(1), answered: 9),
                     session("codex", at: hours(1), answered: 9, agent: .codex),
                     session("open", at: hours(1), answered: 9),
                     session("noTally", at: hours(1), tally: false),
                     session("n1", at: hours(2), answered: 4),
                     session("n1:agent-a", at: hours(2), answered: 1, parent: "n1"),
                     session("sub", project: "\(atlas)/packages/ui", at: hours(3), answered: 2)]
        let f = try #require(followUp(w, after: after))
        #expect(f.counts == [5, 2], "the spawned run's prompt counts with its session; a folder below the root is in scope")
        // After an undo nothing more is waited for.
        let undone = try #require(followUp(w, after: after + [session("late", at: hours(8), answered: 7)], undoneAt: hours(4)))
        #expect(undone.counts == [5, 2])
        #expect(undone.sentence == "Undone after 2 sessions: 5 and 2 prompts")
        #expect(followUp(w, after: [], undoneAt: hours(1)) == nil, "undone before any session: nothing to show")
    }

    /// Kept once found, recounted while the transcript lasts, and never replaced by a later session.
    @Test func aSessionFoundIsKept() throws {
        let w = watch()
        let found = w.resolved(appliedAt: now, undoneAt: nil, sessions: before() + [session("n1", at: hours(2), answered: 1)])
        #expect(found.after.map(\.answered) == [1])
        // Still running when first read: the count goes on.
        let grown = found.resolved(appliedAt: now, undoneAt: nil, sessions: before() + [session("n1", at: hours(2), answered: 3)])
        #expect(grown.after.map(\.answered) == [3])
        // Its transcript gone: the last count read stays, and a later session takes the next place, not its place.
        let aged = grown.resolved(appliedAt: now, undoneAt: nil, sessions: [session("n2", at: hours(6), answered: 2)])
        #expect(aged.after.map(\.sessionID) == ["n1", "n2"])
        #expect(aged.after.map(\.answered) == [3, 2])
    }

    /// A ledger written before the field existed still decodes, with nothing to follow.
    @Test func anOlderLedgerRowDecodes() throws {
        let row = #"{"id":"r","appliedAt":0,"fixID":"f","fixLabel":"Allow","writes":[],"metrics":[],"before":[],"after":[]}"#
        let record = try JSONDecoder().decode(FixRecord.self, from: Data(row.utf8))
        #expect(record.prompts == nil)
        var withWatch = record
        withWatch.fixKind = ruleFix
        withWatch.prompts = watch().resolved(appliedAt: now, undoneAt: nil, sessions: before() + [session("n1", at: hours(2), answered: 4)])
        let again = try JSONDecoder().decode(FixRecord.self, from: JSONEncoder().encode(withWatch))
        #expect(again.prompts == withWatch.prompts)
        #expect(again.fixKind == ruleFix)
    }
}

/// The model wires the watch into the ledger and the card: built at apply, resolved at every rebuild, and kept.
@MainActor
@Suite(.sandboxedWrites)
struct PromptFollowUpModelTests {
    private func model(records: [FixRecord]) async -> AppModel {
        let folder = TestSandbox.tempDirectory("t93-\(UUID().uuidString)")
        let ledger = FixLedger(file: folder.appending(path: "fix-ledger.json"))
        for r in records { _ = await ledger.append(r) }
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("t93"))!
        defaults.set((try? JSONEncoder().encode(Preferences.Stored())) ?? Data(), forKey: "herdway.preferences.v1")
        let model = AppModel(ledger: ledger, preferences: Preferences(defaults: defaults),
                             reviews: FindingReviewStore(file: folder.appending(path: "reviews.json")))
        await model.loadLedgerForTesting()
        return model
    }

    private func index(_ sessions: [SessionRecord]) -> SessionIndex {
        var idx = SessionIndex()
        idx.sessions = sessions
        idx.indexedAt = hours(20)
        return idx
    }

    @Test func theCardFollowsTheNextThreeSessions() async throws {
        let record = FixRecord(id: "r", appliedAt: now, fixID: "f", fixLabel: "Allow `npm test *` in this project", fixKind: ruleFix,
                               findingID: "prompts.repeated.x.y", findingTitle: "You approved `npm test` 9 times across 4 sessions in the last 30 days",
                               agent: .claude, writes: [FileWrite(path: "\(atlas)/.claude/settings.local.json", change: .replaced)],
                               metrics: [], before: [], after: [],
                               prompts: PromptWatch.build(for: ruleFix, sessions: before(), at: now))
        let m = await model(records: [record])
        m.sessions = index(before())
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.prompts?.stage == .waiting)
        let next = [session("n1", at: hours(2), answered: 4), session("n2", at: hours(5), answered: 2), session("n3", at: hours(9), answered: 3)]
        m.sessions = index(before() + next)
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.prompts?.sentence == "Your next 3 sessions answered 4, 2 and 3 prompts; the median before was 11")
        // Kept on the record, so it outlives the transcripts it came from.
        #expect(m.fixRecords.first?.prompts?.after.map(\.answered) == [4, 2, 3])
        m.sessions = index([])
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.prompts?.counts == [4, 2, 3])
    }
}

/// The follow-up as it reads on the card under the finding: waiting, part of the way, and done.
@MainActor
@Suite struct PromptFollowUpRenderTests {
    @Test func theOutcomeStripCarriesTheFollowUp() throws {
        let model = designModel()
        let w = PromptWatch.build(for: ruleFix, sessions: before(), at: now)!
        let stages: [(String, [SessionRecord])] = [("waiting", []), ("partial", [session("n1", at: hours(2), answered: 4)]),
                                                   ("done", [session("n1", at: hours(2), answered: 4), session("n2", at: hours(5), answered: 2),
                                                             session("n3", at: hours(9), answered: 3)])]
        for (name, after) in stages {
            let followUp = try #require(PromptFollowUp.make(w.resolved(appliedAt: now, undoneAt: nil, sessions: before() + after), undoneAt: nil))
            let outcome = FixOutcome(id: name, recordID: name, findingID: "prompts.repeated.x.y",
                                     findingTitle: "You approved `npm test` 9 times across 4 sessions in the last 30 days",
                                     fixLabel: "Allow `npm test *` in this project", appliedAt: now, lines: [], note: nil,
                                     undo: .available, check: .complete, prompts: followUp)
            for scheme in [ColorScheme.light, .dark] {
                try renderForReview(FixOutcomeStrip(outcome: outcome, showTitle: true).environmentObject(model)
                                        .frame(width: 560).padding(16).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 592, height: 150),
                                    name: "t93-strip-\(name)-\(scheme == .dark ? "dark" : "light")")
            }
        }
    }
}

/// The card and the preview as a person meets them: the finding expanded with its ⓘ, and the sheet for a file that has
/// rules (one new line) and for one that does not exist yet (the whole file). Captures land in `HERDWAY_UI_REVIEW_DIR`.
@MainActor
@Suite(.sandboxedWrites)
struct PromptRuleRenderTests {
    @Test func theCardAndThePreviewLayOut() throws {
        let model = designModel()
        let finding = try #require(findings(repeated()).first)
        for scheme in [ColorScheme.light, .dark] {
            try renderForReview(FindingRow(finding: finding, expanded: true, onToggle: {}).environmentObject(model)
                                    .frame(width: 760).padding(16).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 792, height: 520), name: "t93-card-\(scheme == .dark ? "dark" : "light")")
        }
        let existing = TestSandbox.tempDirectory("t93-render-existing").path + "/.claude/settings.local.json"
        try FileManager.default.createDirectory(atPath: (existing as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(git status)\"\n    ]\n  }\n}\n".utf8).write(to: URL(fileURLWithPath: existing))
        let created = TestSandbox.tempDirectory("t93-render-new").path + "/.claude/settings.local.json"
        for (name, file) in [("existing", existing), ("created", created)] {
            let fix = FixAction(label: "Allow `npm test *` in this project", kind: .claudePermissionAllow(settingsFile: file, rule: "Bash(npm test *)"))
            let plan = try FixPlanner.plan(fix, finding: finding)
            for scheme in [ColorScheme.light, .dark] {
                try renderForReview(ChangePreviewSheet(plan: plan).environmentObject(model).preferredColorScheme(scheme),
                                    size: NSSize(width: 660, height: 560), name: "t93-preview-\(name)-\(scheme == .dark ? "dark" : "light")")
            }
        }
    }
}

// MARK: - The words

@Suite struct PromptRuleWordsTests {
    /// Every sentence T93 adds, in every state: no verdict (§3 rule 3), no cause, nothing promised about what Claude Code
    /// does next (L29), no exclamation.
    @Test func noSentenceCarriesAVerdictACauseOrAPromise() throws {
        let w = PromptWatch.build(for: ruleFix, sessions: before(), at: now)!
        let short = PromptWatch.build(for: ruleFix, sessions: Array(before().suffix(1)), at: now)!
        let afters = [[], [session("n1", at: hours(2), answered: 1)],
                      [session("n1", at: hours(2), answered: 4), session("n2", at: hours(5), answered: 2), session("n3", at: hours(9), answered: 3)]]
        var followUps: [PromptFollowUp] = []
        for watch in [w, short] {
            for after in afters {
                for undone in [nil, hours(10)] as [Date?] {
                    if let f = PromptFollowUp.make(watch.resolved(appliedAt: now, undoneAt: undone, sessions: before() + after), undoneAt: undone) {
                        followUps.append(f)
                    }
                }
            }
        }
        let file = "\(atlas)/.claude/settings.local.json"
        var texts = [PromptRuleCopy.title(prefix: "npm test", approvals: 9, sessions: 4),
                     PromptRuleCopy.title(prefix: "make", approvals: 1, sessions: 1),
                     PromptRuleCopy.label(prefix: "npm test"),
                     PromptRuleCopy.detail(prefix: "npm test", rule: "Bash(npm test *)", project: atlas, file: file, creates: true),
                     PromptRuleCopy.detail(prefix: "npm test", rule: "Bash(npm test *)", project: atlas, file: file, creates: false),
                     PromptRuleCopy.info, FindingLimitation.agentHonoursRules.explanation,
                     PromptRuleCopy.perSessionEvidence([3, 2, 2]), PromptRuleCopy.filesEvidence(["\(home)/.claude/settings.json", file]),
                     PromptRuleCopy.alreadyAllowed(rule: "Bash(npm test *)", existing: "Bash(npm test:*)", file: file),
                     PromptRuleCopy.alreadyAllowed(rule: "Bash(npm test *)", existing: nil, file: file),
                     FixPlanner.effect(for: ruleFix),
                     FixPlan(fix: FixAction(label: "x", kind: ruleFix), finding: nil,
                             files: [FixPlan.FileChange(path: file, before: nil, after: "{}\n", shaBefore: nil, validation: .json)],
                             effect: "", recovery: .undo).recoveryText]
        for creates in [true, false] {
            for inGit in [true, false] { texts.append(PromptRuleCopy.effect(rule: "Bash(npm test *)", file: file, creates: creates, inGit: inGit)) }
        }
        texts += followUps.flatMap { [$0.sentence, $0.explanation] }
        texts += findings(repeated()).flatMap { [$0.title, $0.detail] + $0.evidence + $0.fixes.map(\.label) }
        #expect(followUps.count >= 8)
        for text in texts {
            #expect(!text.isEmpty)
            let lower = text.lowercased()
            for word in ["outage", "down", "unsafe", "dangerous", "safe", "harmless", "because", "will", "guarantee", "stop asking"] {
                #expect(lower.range(of: "\\b\(word)\\b", options: .regularExpression) == nil, "“\(word)” in: \(text)")
            }
            #expect(!text.contains("!"), "an exclamation in: \(text)")
        }
    }
}
