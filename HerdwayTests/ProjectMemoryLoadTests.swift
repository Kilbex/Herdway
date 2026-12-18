import AppKit
import Foundation
import MemoPierKit
import MemoPierWire
import SwiftUI
import Testing
@testable import Herdway

/// Opt-in bounded qualification: real memory store, native views and synthetic session publications.
@MainActor
@Suite(.sandboxedWrites, .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_MEMORY_LOAD_PROBE"] == "1"))
struct ProjectMemoryLoadTests {
    @Test func memoryTrafficDuringLargeSessionPublication() async throws {
        let root = TestSandbox.workNotesRoot.appending(path: "load-" + UUID().uuidString)
        let home = root.appending(path: "home"), project = root.appending(path: "project")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let client = ProjectMemoryClient(home: home)
        let snapshot = try await client.setEnabled(path: project.path, enabled: true)
        let id = try #require(snapshot.project?.id)
        for i in 0..<64 {
            try await client.save(path: project.path, item: nil,
                                  summary: "Load fixture release decision \(i)", content: "Synthetic qualification evidence \(i)")
        }
        let model = InventoryFixture.model()
        var index = ScanInteractionResourceTests.index(count: 12_000)
        #expect(await model.publishSessionIndex(index))
        let view = VStack {
            ScrollView { ProjectMemoryCard(path: project.path, exists: true, client: client, initiallyExpanded: true) }
                .frame(height: 340)
            SessionsView().environmentObject(model)
        }.defaultAppStorage(InMemoryDefaults()).frame(width: 1_360, height: 900)
        let (window, _) = RightClick.host(view, size: NSSize(width: 1_360, height: 900))
        defer { window.close() }
        let initial = Memory.physicalFootprint()
        // Twenty distinct eligible turn ends, five in each of four projects.
        // The production catch-up bound and serialized writer run during the
        // same publications and agent traffic as the round-15 measurement.
        var ended: [SessionRecord] = []
        for projectIndex in 0..<4 {
            let folder = projectIndex == 0 ? project : root.appending(path: "project-\(projectIndex)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try await client.setEnabled(path: folder.path, enabled: true)
            try await client.setWorkNotes(path: folder.path, enabled: true)
            for i in 0..<5 {
                let at = Date().addingTimeInterval(-120)
                var row = MemoryWorkflowTests().record("end-\(projectIndex)-\(i)", path: folder.path, at: at)
                row.endedAt = at.addingTimeInterval(60); row.userMessages = 1
                row.firstPrompt = "Synthetic load request."; row.firstPromptCharacters = row.firstPrompt.count
                row.transcriptPath = folder.appending(path: "turn-\(i).jsonl").path
                let object: [String: Any] = ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "SYNTHETIC_LOAD_NOTE: fixture completed."]]]]
                try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: row.transcriptPath))
                try FileManager.default.setAttributes([.modificationDate: row.endedAt!], ofItemAtPath: row.transcriptPath)
                ended.append(row)
            }
        }
        // The Overview displays at most five results. Read those ends with no view cache, off-main,
        // while the full 12,000-session index is published; the other rows need no transcript read.
        let visible = Array(ended.prefix(5))
        let coldReplies = await Task.detached(priority: .utility) {
            let start = ContinuousClock.now
            let replies = visible.map { LastWordsReader.read($0).reply?.text }
            let elapsed = start.duration(to: .now).components
            return (replies.compactMap { $0 }.count, Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
        }.value
        #expect(coldReplies.0 == 5)
        #expect(coldReplies.1 < 150)
        let noteClient = RecordingWorkNoteClient(client), runner = WorkNoteRunner()
        let noteInput = WorkNoteRunInput(records: ended, roots: Dictionary(uniqueKeysWithValues: ended.map { ($0.id, $0.id) }), git: GitSnapshot())
        let noteTraffic = Task.detached { await runner.run(noteInput, client: noteClient, trigger: .turnEnd, labels: MemoryLabels()) }
        let traffic = Task.detached { () -> Int in
            let connection = MemoryConnection(locations: Locations(home: home), path: project.path,
                                              actor: "codex", project: id, profile: .agent)
            var successes = 0
            for i in 0..<80 {
                let result = connection.execute(MemoryRequest(operation: i.isMultiple(of: 4) ? "remember" : "recall",
                    parameters: i.isMultiple(of: 4)
                    ? ["summary": .string("Concurrent load decision \(i)"), "kind": .string("decision"),
                       "evidence": .string("Synthetic load fixture")]
                    : ["query": .string("load release decision")]))
                if result.ok { successes += 1 }
                try await Task.sleep(for: .milliseconds(30))
            }
            return successes
        }
        var samples: [Double] = [], footprints: [UInt64] = []
        for round in 0..<20 {
            index.sessions[round].title = "Publication \(round)"
            let start = ContinuousClock.now
            let command = Task { @MainActor in
                model.sessionSelection = index.sessions[round].id
                let elapsed = start.duration(to: .now).components
                return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            }
            #expect(await model.publishSessionIndex(index))
            _ = try await client.memories(path: project.path, query: "release", source: "")
            samples.append(await command.value)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            footprints.append(Memory.physicalFootprint())
        }
        #expect(try await traffic.value == 80)
        await noteTraffic.value
        let puts = await noteClient.count()
        #expect(puts == 20)
        #expect(model.sessions.sessions.count == 12_000)
        let result: [String: Any] = ["records": 12_000, "initialMemories": 64, "agentCalls": 80,
            "publications": 20, "turnEnds": 20, "workNoteProjects": 4, "workNotePuts": puts,
            "schedulingMilliseconds": samples, "schedulingP95Milliseconds": samples.sorted()[18],
            "initialPhysicalFootprint": initial, "physicalFootprints": footprints,
            "coldReplyReads": coldReplies.0, "coldReplyMilliseconds": coldReplies.1,
            "note": "In-process agent API and native views; scheduling latency is not click-to-display latency or a leak diagnosis."]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print("PROJECT_MEMORY_LOAD \(String(decoding: data, as: UTF8.self))")
    }
}
