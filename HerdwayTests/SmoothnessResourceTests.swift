import AppKit
import Combine
import SwiftUI
import Testing
@testable import Herdway

/// Paired Release probe. Synthetic records and native observation; no scanner, agent stores or MCP.
@MainActor @Suite(.sandboxedWrites, .serialized,
                 .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_SMOOTHNESS_PROBE"] == "1"))
struct SmoothnessResourceTests {
    private final class Counts {
        var values: [String: Int] = [:]
        func record(_ key: String) { values[key, default: 0] += 1 }
    }

    /// These readers use the same EnvironmentObject boundary as the production modules. A quota clock
    /// tick must reach its reader while leaving inventory, session and diagnostic readers idle.
    private struct Reader: View {
        @EnvironmentObject var model: AppModel
        let key: String
        let counts: Counts
        var body: some View {
            counts.record(key)
            return Text(value)
        }
        private var value: String {
            switch key {
            case "clock": String(model.quotaDisplayDate.timeIntervalSince1970)
            case "quota": String(model.quota.readAt?.timeIntervalSince1970 ?? 0)
            case "selection": model.sessionSelection ?? "none"
            case "browser": model.capabilityBrowser.search(.skills)
            case "inventory": String(model.inventory.skills.count)
            case "sessions": String(model.sessions.sessions.count)
            default: String(model.findings.count)
            }
        }
    }

    @Test func scopedUpdatesAndQuotaAttribution() async throws {
        let model = AppModel(), counts = Counts()
        let index = ScanInteractionResourceTests.index(count: 12_000)
        #expect(await model.publishSessionIndex(index))
        let keys = ["clock", "quota", "selection", "browser", "inventory", "sessions", "doctor"]
        let host = NSHostingView(rootView: VStack {
            ForEach(keys, id: \.self) { Reader(key: $0, counts: counts) }
        }.environmentObject(model))
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await settle(host)
        counts.values = [:]
        var broadcasts = 0
        let subscription = model.objectWillChange.sink { broadcasts += 1 }
        let start = ContinuousClock.now
        for i in 1...12 {
            model.quotaDisplayDate = Date(timeIntervalSince1970: Double(i * 30))
            model.quota.readAt = model.quotaDisplayDate
            model.sessionSelection = "fixture-\(i)"
            model.capabilityBrowser.searches[.skills] = "skill \(i)"
            try await settle(host)
        }
        let updateSeconds = Self.seconds(start.duration(to: .now))
        withExtendedLifetime(subscription) {}

        let now = Date()
        let windowQuota = QuotaWindow(agent: .claude, label: "7-day", usedPercent: 40,
                                      resetsAt: now.addingTimeInterval(86_400), windowSeconds: 7 * 86_400,
                                      fetchedAt: now, plan: nil, source: "/fixture/quota", note: nil)
        let burnStart = ContinuousClock.now
        var total = 0
        for _ in 0..<24 { total += model.burn(in: windowQuota).tokenTotal }
        let burnSeconds = Self.seconds(burnStart.duration(to: .now))
        #expect(total == 24 * 12_000 * 100)
        for key in ["clock", "quota", "selection", "browser"] { #expect(counts.values[key, default: 0] >= 12) }
        let payload: [String: Any] = ["records": 12_000, "updateBatches": 12, "broadcasts": broadcasts,
                                      "bodyEvaluations": counts.values, "updateSecondsIncludingSettles": updateSeconds,
                                      "attributionReads": 24, "attributionSeconds": burnSeconds,
                                      "physicalFootprintBytes": Memory.physicalFootprint()]
        print("SMOOTHNESS \(String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self))")
    }

    private func settle(_ host: NSView) async throws {
        try await Task.sleep(for: .milliseconds(20))
        host.layoutSubtreeIfNeeded()
    }

    private static func seconds(_ value: Duration) -> Double {
        Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
    }
}
