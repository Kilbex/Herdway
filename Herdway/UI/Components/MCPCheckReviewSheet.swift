import SwiftUI

/// Keep all requested names readable, including a long list that would be truncated in an alert.
struct MCPCheckReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: MCPCheckApproval
    let busy: Bool
    let approve: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                SuiteBadge(project: .mcpTare, suffix: "EXPLICIT CHECK REVIEW")
                HStack(spacing: 12) {
                    IconTile(symbol: "hand.raised", tint: HerdwayTheme.signal, size: 32)
                    Text("Review this MCP check")
                        .font(.herdwayPageTitle)
                        .tracking(-0.5)
                }
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HerdwayTheme.surface)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let origin = request.origin {
                        field("Destination", origin)
                        Text("Herdway will send a handshake and ask this service what it offers. Its URL and headers can include private values. Only continue if you trust this destination with them.")
                            .font(.callout).foregroundStyle(.secondary)
                        if origin.hasPrefix("http://") {
                            Label("HTTP sends these values without encryption.", systemImage: "exclamationmark.triangle")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.caution)
                        }
                        field("Variables used in the URL or headers", request.variables.sorted().joined(separator: ", "))
                        field("Configured headers", request.headerNames.joined(separator: ", "))
                    } else if let program = request.program {
                        field("Program", program)
                        if let cwd = request.workingDirectory, cwd != request.project { field("Working directory", cwd) }
                        Text("Herdway will run the configured command with your login environment. The program can read your files and credentials and use the network. Only continue if you trust this project and its command.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    field("Project", request.project)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Text("Applies to this check only.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Allow Once") {
                    approve()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 520, height: 440)
        .background(HerdwayTheme.canvas)
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.herdwayEyebrow).tracking(0.8).foregroundStyle(.secondary)
            Text(verbatim: value.isEmpty ? "None" : value)
                .font(.herdwayMono)
                .textSelection(.enabled)
        }
        .herdwayWell(radius: Metrics.tileRadius, padding: 10)
    }
}
