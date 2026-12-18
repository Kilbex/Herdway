import Foundation
import Darwin
import Testing
@testable import Herdway

/// Same synthetic workload on each revision; opt in only for a quiet Release measurement.
@Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_UI_RESOURCE_PROBE"] == "1"))
struct UIOptimizationResourceTests {
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    private func report(_ name: String, since start: ContinuousClock.Instant, values: [String: Double] = [:]) throws {
        let duration = start.duration(to: .now).components
        var result = values
        result["seconds"] = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print("UI_PERFORMANCE \(name) \(String(decoding: data, as: UTF8.self))")
    }

    static func catalog(count: Int) -> PaletteCatalog {
        PaletteCatalog(items: (0..<count).map { i in
            PaletteItem(id: "session/\(i)", kind: .session, title: "Session \(i % 100) review",
                        subtitle: "Workspace · agent", symbol: "text.bubble", target: .session(id: "\(i)"),
                        recency: Date(timeIntervalSince1970: Double(i % 500)), keywords: "prompt context")
        })
    }

    @Test func paletteSearch() throws {
        let catalog = Self.catalog(count: 12_000)
        for query in ["session", ""] {
            let cpu = Self.cpuSeconds()
            let start = ContinuousClock.now
            var count = 0
            for _ in 0..<40 { count += catalog.search(query).flatMap(\.items).count }
            #expect(count > 0)
            try report(query.isEmpty ? "palette-recent" : "palette-search", since: start,
                       values: ["records": 12_000, "iterations": 40, "results": Double(count),
                                "cpuSeconds": Self.cpuSeconds() - cpu])
        }
    }

    @Test func staleTimelineRead() throws {
        let directory = TestSandbox.tempDirectory("timeline-read-resource")
        let cache = TimelineCache(directory: directory)
        let key = TimelineCacheKey(parserVersion: 1, builtBy: "current", path: "/fixture/session.jsonl",
                                   size: 10, modified: 1, recordID: "claude|fixture", agent: .claude,
                                   contextWindow: nil, model: nil, calibration: "", metadata: "")
        var stale = key
        stale.builtBy = "previous-build"
        var header = try JSONEncoder().encode(stale)
        header.append(0x0A)
        let url = directory.appending(path: TimelineCache.fileName(for: key))
        try header.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 24_000_000)
        try handle.close()
        var before = rusage(), after = rusage()
        getrusage(RUSAGE_SELF, &before)
        let cpu = Self.cpuSeconds()
        let start = ContinuousClock.now
        for _ in 0..<8 { #expect(autoreleasepool { cache.read(key) } == .otherBuild) }
        getrusage(RUSAGE_SELF, &after)
        try report("stale-timeline", since: start,
                   values: ["fileBytes": 24_000_000, "iterations": 8,
                            "cpuSeconds": Self.cpuSeconds() - cpu,
                            "additionalPeakRSSBytes": Double(max(0, after.ru_maxrss - before.ru_maxrss))])
    }
}
