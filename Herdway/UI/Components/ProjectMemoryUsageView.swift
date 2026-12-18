import MemoPierKit
import SwiftUI

struct ProjectMemoryUsageView: View {
    let usage: MemoryJSON
    private func count(_ key: String) -> Int { Int(usage[key]?.number ?? 0) }

    var body: some View {
        DisclosureGroup("Last 14 days: \(count("recalls")) recalls · \(count("empty_recalls")) empty · \(count("saves")) saves") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Queries and result counts are logged locally. Activity does not prove benefit; review actual answers and repeated corrections.")
                if count("unmeasured_recalls") > 0 {
                    Text("\(count("unmeasured_recalls")) older recalls have no result count.")
                        .font(.system(size: 11, design: .monospaced))
                }
                let misses = usage["recent_empty_recalls"]?.array ?? []
                ForEach(Array(misses.enumerated()), id: \.offset) { _, event in
                    Text("\(event["actor"]?.string ?? "Agent"): \(event["detail"]?["query"]?.string ?? "")")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .herdwayWell(radius: Metrics.controlRadius, padding: 10)
            .padding(.top, 4)
        }
        .font(.caption.monospacedDigit().weight(.medium))
    }
}
