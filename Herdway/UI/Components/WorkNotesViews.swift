import SwiftUI

struct ProjectWorkNotePreviewView: View {
    let path: String
    let client: ProjectMemoryClient
    @Environment(\.dismiss) private var dismiss
    @State private var actor = "codex"
    @State private var text: String?
    @State private var startup: String?
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SuiteBadge(project: .memoPier, suffix: "WORK NOTE PREVIEW")
            Text("What the next agent gets").font(.herdwayPageTitle).tracking(-0.4)
            Picker("Receiving agent", selection: $actor) {
                Text("Codex").tag("codex"); Text("Claude Code").tag("claude-code"); Text("Antigravity").tag("antigravity")
            }.pickerStyle(.segmented)
            Text("At session start").font(.herdwaySectionTitle)
            Text(startup ?? "No work-note line is available for this agent.")
                .font(.callout).textSelection(.enabled)
                .herdwayWell(radius: Metrics.tileRadius, padding: 10)
            Text("When it calls pickup").font(.herdwaySectionTitle)
            ScrollView {
                if let text { Text(text).font(.herdwayMono).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                else if error == nil { ProgressView("Reading the exact preview…") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .herdwayWell(radius: Metrics.tileRadius, padding: 12)
            if let error { Text(error).foregroundStyle(.critical).textSelection(.enabled) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24)
        .frame(width: 840, height: 700)
        .background(HerdwayTheme.canvas)
        .task(id: actor) {
            text = nil; startup = nil; error = nil
            do {
                let value = try await client.workNotePreview(path: path, actor: actor)
                guard !Task.isCancelled else { return }
                text = value.text; startup = value.startup
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
