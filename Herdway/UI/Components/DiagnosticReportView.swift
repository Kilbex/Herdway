import SwiftUI
import UniformTypeIdentifiers

/// Help ▸ Diagnostic Report: the text a problem report needs, shown in full before it is copied or saved.
struct DiagnosticReportView: View {
    @EnvironmentObject private var model: AppModel
    @State private var text = ""
    @State private var crashes: [CrashSummary] = []
    @State private var notice: String?
    @State private var document: PlainTextDocument?
    @State private var exporting = false
    @State private var refreshRevision = 0
    @State private var refreshing = false
    @State private var refreshToken = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: "doc.text.magnifyingglass", tint: HerdwayTheme.accentText, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Diagnostic report").font(.herdwayPageTitle).tracking(-0.5)
                    Text("What a problem report needs: versions, what the last scan did step by step, what it could not read, and Herdway's recent crashes. Counts, not the contents of your files. Herdway sends nothing; copy it into your message if you want to.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HerdwayTheme.surface)

            ScrollView {
                Text(text.isEmpty ? HerdwayL10n.string("Gathering…") : text)
                    .font(.herdwayMono)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(HerdwayTheme.canvas)
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }

            HStack(spacing: 10) {
                if let newest = crashes.first {
                    Button("Show Crash Report in Finder") { reveal(newest) }
                        .buttonStyle(.bordered)
                }
                Button("Update") { refreshRevision &+= 1 }
                    .buttonStyle(.bordered)
                    .disabled(refreshing)
                Spacer()
                if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                Button("Save…") {
                    document = PlainTextDocument(text: text)
                    exporting = true
                }
                .buttonStyle(.bordered)
                .disabled(text.isEmpty)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    notice = HerdwayL10n.string("Copied")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(text.isEmpty)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(minWidth: 620, minHeight: 480)
        .background(HerdwayTheme.canvas)
        .task(id: refreshRevision) { await rebuild() }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "Herdway diagnostic report.txt") { result in
            switch result {
            case .success: notice = HerdwayL10n.string("Saved")
            case .failure(let error): notice = HerdwayL10n.format("Could not save: %@", error.localizedDescription)
            }
        }
    }

    private func rebuild() async {
        let token = UUID()
        refreshToken = token
        refreshing = true
        defer { if refreshToken == token { refreshing = false } }
        notice = nil
        // The crash folder is read off the main actor; everything else is what the model already holds.
        let worker = Task.detached(priority: .userInitiated) { CrashReports.scan() }
        let found = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, refreshToken == token else { return }
        crashes = found.summaries
        text = DiagnosticReport.render(model.diagnosticReportInput(crashes: found.summaries, unreadableCrashReports: found.unreadable))
    }

    private func reveal(_ crash: CrashSummary) {
        let candidates = CrashReports.directories().map { $0.appending(path: crash.file) }
        if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            NSWorkspace.shared.activateFileViewerSelecting([found])
        } else if let folder = CrashReports.directories().first {
            NSWorkspace.shared.open(folder)
        }
    }
}

/// A text file for `fileExporter`.
struct PlainTextDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    var text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
