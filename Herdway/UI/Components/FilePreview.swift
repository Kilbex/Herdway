import SwiftUI

/// Selection-driven reads never wait for disk on the main actor. A new selection immediately replaces
/// the old preview with a named waiting state; cancelled reads cannot paint over the next selection.
struct FilePreview: View {
    enum Format: Hashable, Sendable { case markdown, prompt, script }
    private struct LoadKey: Hashable {
        let path: String?
        let revision: String
        let format: Format
        let retry: Int
    }
    struct Document: Sendable {
        let text: String?
        let blocks: [MarkdownPreview.Block]
        let truncated: Bool
    }

    let path: String?
    var revision = ""
    var format: Format = .markdown
    var emptyMessage = "This file is empty."
    @State private var document: Document?
    @State private var loadedKey: LoadKey?
    @State private var retry = 0

    private var key: LoadKey { LoadKey(path: path, revision: revision, format: format, retry: retry) }

    var body: some View {
        Group {
            if path == nil {
                message(emptyMessage, symbol: "terminal")
            } else if loadedKey != key {
                VStack(spacing: 10) {
                    IconTile(symbol: "doc.text.magnifyingglass", tint: HerdwayTheme.accentText, size: 36)
                    Text("Opening preview…").font(.herdwaySectionTitle)
                    Text("You can keep exploring while this file opens.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(HerdwayTheme.canvas)
                .accessibilityElement(children: .combine)
            } else if let document, let text = document.text {
                if text.isEmpty { message(emptyMessage, symbol: "doc.text") }
                else {
                    VStack(spacing: 0) {
                        if document.truncated {
                            Text("Showing the beginning of this file. Open its path above for the full text.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(HerdwayTheme.inset)
                                .overlay(alignment: .bottom) { Divider() }
                        }
                        if format == .script {
                            ScrollView {
                                Text(text).font(.herdwayMono).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            }
                            .background(HerdwayTheme.surface)
                        } else {
                            MarkdownPreview(text: text, preparedBlocks: document.blocks)
                                .background(HerdwayTheme.surface)
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    message("This file couldn’t be opened.", symbol: "doc.badge.ellipsis")
                    Button("Try again") { retry += 1 }.buttonStyle(.bordered)
                }
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(HerdwayTheme.canvas)
            }
        }
        .task(id: key) {
            let requestKey = key
            document = nil
            loadedKey = nil
            guard let path else { return }
            let result = await Self.load(path: path, format: format)
            guard !Task.isCancelled else { return }
            document = result
            loadedKey = requestKey
        }
    }

    private func message(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.callout).foregroundStyle(.secondary)
            .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(HerdwayTheme.canvas)
    }

    static func load(path: String, format: Format) async -> Document {
        let worker = Task.detached(priority: .userInitiated) {
            let limit = format == .script ? 200_000 : 400_000
            // This is a deliberate preview. Keep the IO deadline and outstanding-read cap, but don't
            // inherit a scan's spent timeout budget for unrelated folders.
            let result = GuardedIO.readData(URL(fileURLWithPath: path), maxBytes: limit + 1, budgeted: false)
            guard !Task.isCancelled, let data = result.data else {
                return Document(text: nil, blocks: [], truncated: false)
            }
            var text = String(decoding: data.prefix(limit), as: UTF8.self)
            let shortened = format == .script && text.count > 20_000
            if format == .prompt { text = FrontMatter.parse(text).body }
            if format == .script { text = String(text.prefix(20_000)) }
            return Document(text: text, blocks: format == .script ? [] : MarkdownPreview.blocks(of: text),
                            truncated: data.count > limit || shortened)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
