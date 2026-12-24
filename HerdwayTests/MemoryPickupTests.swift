import Foundation
import MemoPierKit
import SwiftUI
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct MemoryPickupTests {
    func session(_ id: String, agent: AgentKind, time: Double, path: String = "/fixture") -> SessionRecord {
        var row = MemoryActivityTests().session(id, agent: agent, at: Date(timeIntervalSince1970: time))
        row.projectPath = path
        row.hostSurface = agent == .codex ? .codexTerminal : .claudeTerminal
        row.firstPromptCharacters = 600
        return row
    }
    @MainActor @Test func inspectorShowsTheNoteActuallyReadAfterAnEarlierEmptyAttempt() {
        let prior = session("prior", agent: .claude, time: 100)
        var row = session("receiving", agent: .codex, time: 200)
        row.memoryDelivery = .init(toolsListed: true, startupText: true, pickupLine: true)
        row.memoryCalls = [MemoryCall(id: "empty", tool: "pickup", outcome: "none"),
                           MemoryCall(id: "read", tool: "pickup", outcome: "found", pickupAgent: "Claude Code", pickupAgeSeconds: 600),
                           MemoryCall(id: "later-missing-id", tool: "pickup", outcome: "none")]
        let text = SessionPickupView(session: row, source: prior, selectSource: {}).delivery
        #expect(text.contains("pickup called")); #expect(text.contains("Claude Code’s note"))
        #expect(!text.contains("No work note was available")); #expect(!text.contains("not called"))
    }
    @Test func latestOtherAgentNotAdjacentAlternationAndStrictTimes() {
        let a = session("a", agent: .claude, time: 100)
        let b = session("b", agent: .codex, time: 200)
        let c = session("c", agent: .codex, time: 300)
        let late = session("late", agent: .codex, time: 86601)
        let same = session("same", agent: .codex, time: 100)
        let sources = MemoryPickups.sources([a, b, c, late, same])
        #expect(sources[b.id]?.id == a.id)
        #expect(sources[c.id]?.id == a.id)
        #expect(sources[late.id] == nil)
        #expect(sources[a.id] == nil)
        #expect(sources[same.id] == nil)
        #expect(SessionChip.matching(.pickups, in: [a, b, c], roots: [:]).isEmpty)
    }
    @Test func subagentsNonInteractiveUnknownAndDifferentProjectsNeverBecomeSources() {
        var child = session("child", agent: .claude, time: 100); child.isSubagent = true
        var exec = session("exec", agent: .claude, time: 110); exec.hostSurface = .claudeNonInteractive
        var unknown = session("unknown", agent: .claude, time: 120); unknown.hostSurface = .unknown
        let other = session("other", agent: .claude, time: 130, path: "/different")
        let receiver = session("receiver", agent: .codex, time: 200)
        #expect(MemoryPickups.sources([child, exec, unknown, other, receiver]).isEmpty)
    }
    @Test func worktreesUseMemoryGroupAndOpeningCountsExcludeUnknownCounts() throws {
        let source = session("source", agent: .claude, time: 100, path: "/main")
        var receiver = session("receiver", agent: .codex, time: 200, path: "/tree")
        receiver.firstPromptCharacters = 900
        let scope = try JSONDecoder().decode(SessionMemoryScope.self, from: Data(#"{"path":"/tree","projectRoot":"/main","projectID":"p","enabled":true,"readable":true}"#.utf8))
        let scopes = ["/tree": scope]
        #expect(MemoryPickups.sources([source, receiver], scopes: scopes)[receiver.id]?.id == source.id)
        let counts = MemoryPickups.openingCounts([source, receiver], scopes: scopes, labels: MemoryLabels(), since: .distantPast)
        #expect(counts["pickup"]?["median_characters"] == .number(900))
    }
    @Test func oldLabelsMigrateAndBothAnswersClearWithoutLosingOtherJudgements() async throws {
        let file = TestSandbox.root.appending(path: UUID().uuidString + "/memory-labels-v1.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let row = session("marked", agent: .codex, time: 200)
        var legacy = MemoryLabels(); legacy.reexplained = [row.id]
        try JSONEncoder().encode(legacy).write(to: file)
        let store = MemoryLabelsStore(file: file)
        #expect(try await store.load().pickupMarks[row.id] == "reexplained")
        #expect(try await store.markPickup(row, value: "clean").pickupMarks[row.id] == "clean")
        #expect(try await store.markPickup(row, value: nil).pickupMarks[row.id] == nil)
        #expect(try await store.markPickup(row, value: "reexplained").pickupMarks[row.id] == "reexplained")
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect((raw?["pickups"] as? [String: String])?[row.id] == "reexplained")
        #expect((raw?["reexplained"] as? [String])?.isEmpty == true)
    }

    @Test func sessionPresentationPromotesSpawnedPickupToTopLevelParent() {
        let parent = session("parent", agent: .claude, time: 100)
        var child = session("parent:agent-1", agent: .claude, time: 110)
        child.isSubagent = true
        child.parentSessionId = "parent"
        child.memoryCalls = [MemoryCall(id: "c1", tool: "pickup", outcome: "found")]
        var index = SessionIndex()
        index.sessions = [child, parent]
        let presentation = SessionPresentation.build(.init(index: index, removed: [], git: GitSnapshot()))
        #expect(presentation.facts.chipMatches[.pickups]?.contains(child.id) == true)
        #expect(presentation.facts.chipMatches[.pickups]?.contains(parent.id) == true)
    }

    @MainActor @Test func refreshPickupSourcesRetriesAgainstNewerPublishedSnapshotWithoutDroppingPickups() async {
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("pickup-refresh")))
        let a = session("a", agent: .claude, time: 100)
        let b = session("b", agent: .codex, time: 200)
        let c = session("c", agent: .codex, time: 300)
        var child = session("a:agent-1", agent: .claude, time: 110)
        child.isSubagent = true
        child.parentSessionId = "a"
        child.memoryCalls = [MemoryCall(id: "p1", tool: "pickup", outcome: "found")]

        var first = SessionIndex(); first.sessions = [b, a]
        var secondBuilder = SessionIndex(); secondBuilder.sessions = [c, b, child, a]
        let second = secondBuilder
        _ = await model.publishSessionIndex(first, revision: 1)

        actor Counter {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let counter = Counter()
        await model.refreshPickupSources { records, scopes, labels in
            let pass = await counter.next()
            if pass == 1 {
                _ = await model.publishSessionIndex(second, revision: 2)
            }
            return MemoryPickups.sources(records, scopes: scopes, labels: labels)
        }
        #expect(await counter.count == 2)
        #expect(model.sessionState.snapshot.presentation.pickupSources[c.id]?.id == a.id)
        #expect(model.chipMatches(.pickups).contains(a.id))
        #expect(model.chipMatches(.pickups).contains(child.id))
    }
}
