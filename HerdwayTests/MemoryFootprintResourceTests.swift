import Foundation
import Testing
@testable import Herdway

/// Opt in with TEST_RUNNER_HERDWAY_MEMORY_RESOURCE_PROBE=1. Run each probe in a fresh Release test host.
@Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_MEMORY_RESOURCE_PROBE"] == "1"))
struct MemoryFootprintResourceTests {
    private static func record(_ i: Int) -> SessionRecord {
        SessionRecord(agent: .claude, sessionId: "session-\(i)", projectPath: "/w/app", title: "Fixture session \(i)", firstPrompt: "",
                      startedAt: Date(timeIntervalSince1970: 1_790_000_000), endedAt: Date(timeIntervalSince1970: 1_790_000_600),
                      models: ["m"], usage: TokenUsage(input: 100), costEstimate: nil, turns: 2, userMessages: 1,
                      toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                      firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                      transcriptPath: "db:fixture:\(i)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                      isSubagent: false, source: nil, resumeCommand: nil)
    }

    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        private var peak: UInt64
        private let baseline: UInt64
        init() {
            baseline = Memory.physicalFootprint()
            peak = baseline
            Thread { [self] in
                while lock.withLock({ running }) {
                    let value = Memory.physicalFootprint()
                    lock.withLock { peak = max(peak, value) }
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }.start()
        }
        func stop() -> UInt64 {
            let final = Memory.physicalFootprint()
            return lock.withLock {
                running = false
                peak = max(peak, final)
                return peak > baseline ? peak - baseline : 0
            }
        }
    }

    private func report(_ name: String, seconds: Double, footprint: UInt64, values: [String: Int]) throws {
        var receipt: [String: Any] = ["probe": name, "seconds": seconds, "additionalPeakFootprintBytes": footprint]
        for (key, value) in values { receipt[key] = value }
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        print("MEMORY_AUDIT " + String(decoding: data, as: UTF8.self))
    }

    @Test func rejectAnObsoleteSessionCache() throws {
        let data: Data = try autoreleasepool {
            var index = SessionIndex()
            index.builtBy = "obsolete-build-for-memory-probe"
            index.priceTableVersion = Pricing.tableVersion
            index.sessions = (0..<8_000).map { i in
                var record = Self.record(i)
                record.toolCalls = Dictionary(uniqueKeysWithValues: (0..<12).map { ("tool-\($0)-\(i)", $0 + 1) })
                record.firstPrompt = String(repeating: "A realistic prompt to retain in the index. ", count: 8) + "\(i)"
                return record
            }
            return try #require(SessionIndexer.encodeCache(index))
        }
        let peak = Peak(), start = ContinuousClock.now
        let result = autoreleasepool { SessionIndexer.classifyCache(data) }
        let elapsed = start.duration(to: .now)
        let footprint = peak.stop()
        #expect(result.index == nil && result.refusal == .otherBuild)
        try report("obsolete-cache", seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                   footprint: footprint, values: ["records": 8_000, "encodedBytes": data.count])
    }

    @Test func retainSearchFindingsWhileTheConsumerIsBusy() async throws {
        let phrase = "The flock appears in this search result. " + String(repeating: "context ", count: 24)
        let url = TestSandbox.tempDirectory("search-memory-probe").appending(path: "transcript.jsonl")
        var content = Data()
        for i in 0..<20 {
            let record: [String: Any] = ["type": "user", "message": ["role": "user", "content": phrase + "\(i)"],
                                         "timestamp": "2026-09-30T10:00:00.000Z", "uuid": "u\(i)"]
            content.append(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]))
            content.append(0x0A)
        }
        try content.write(to: url)
        let targets = (0..<3_000).map {
            TranscriptSearch.Target(id: "session-\($0)", agent: .claude, path: url.path, bytes: FS.fileSize(url))
        }
        let query = try #require(TranscriptSearch.Query("flock"))
        let peak = Peak(), start = ContinuousClock.now
        var findings: [TranscriptSearch.Finding] = []
        for await finding in TranscriptSearch.scan(targets, query: query, workers: 4) { findings.append(finding) }
        let elapsed = start.duration(to: .now)
        var retained = 0, matches = 0
        for finding in findings {
            if case .searched(let result) = finding.outcome { retained += result.passages.count; matches += result.total }
        }
        let footprint = withExtendedLifetime(findings) { peak.stop() }
        #expect(matches == 60_000 && findings.count == 3_000)
        try report("search-buffer", seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
                   footprint: footprint, values: ["sessions": findings.count, "matches": matches, "retainedPassages": retained])
    }
}
