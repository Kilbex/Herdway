import SwiftUI

struct ProjectMemoryBrowser: View {
    let path: String
    let client: ProjectMemoryClient
    var refreshID = 0
    @State private var query = ""
    @State private var source = ""
    @State private var page: ProjectMemoryPage?
    @State private var pagePath: String?
    @State private var selection: String?
    @State private var detail: ProjectMemoryItem?
    @State private var loading = false
    @State private var loadingDetail = false
    @State private var error: String?
    @State private var detailError: String?
    @State private var revision = 0
    @State private var lastFilter: String?
    @State private var lastPath: String?
    @State private var loadToken = UUID()

    private var filterKey: String { "\(path)\u{0}\(query)\u{0}\(source)" }
    private var listKey: String { "\(path)\u{0}\(query)\u{0}\(source)\u{0}\(revision)\u{0}\(refreshID)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Search memories", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search memories")
                    .accessibilityIdentifier("project-memory-search")
                Picker("Source", selection: $source) {
                    Text("All sources").tag("")
                    Text("User").tag("user")
                    Text("Claude Code").tag("claude-code")
                    Text("Codex").tag("codex")
                    Text("Antigravity").tag("antigravity")
                }
                .frame(maxWidth: 170)
                Button("Add memory", systemImage: "plus") { selection = "new" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Add a new project memory")
                    .accessibilityLabel("Add memory")
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.critical)
            }
            if loading {
                ProgressView("Loading memories…").controlSize(.small)
            }
            if let page, !page.items.isEmpty {
                Table(page.items, selection: $selection) {
                    TableColumn("Memory") { item in
                        Text(item.summary).font(.callout).lineLimit(1).help(item.summary)
                    }
                    .width(min: 120, ideal: 180)
                    TableColumn("Source") { item in
                        Text(item.sourceLabel).font(.caption).foregroundStyle(.secondary)
                    }
                    .width(min: 65, ideal: 85, max: 110)
                    TableColumn("Status") { item in
                        Text(item.statusLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(statusColor(item))
                    }
                    .width(min: 65, ideal: 75, max: 90)
                }
                .disabled(loading)
                .frame(height: CGFloat(min(page.items.count, 7)) * 26 + 32)
                .accessibilityIdentifier("project-memory-table")

                HStack(spacing: 8) {
                    Text(page.searching ? "Best matching memories; refine the search for more." : "\(page.items.count) of " + Format.count(page.total ?? page.items.count, "memory", "memories"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if page.nextOffset != nil {
                        Button("Load more") { Task { await more() } }
                            .buttonStyle(.inlineLink)
                            .font(.caption.weight(.medium))
                            .disabled(loading)
                    }
                }
            } else if !loading {
                Text(query.isEmpty && source.isEmpty
                     ? "No memories yet. Add a useful decision, or let a connected agent save one."
                     : "No matching memories.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .herdwayWell(radius: Metrics.tileRadius, padding: 12)
            }
            if loadingDetail {
                ProgressView("Opening memory…").controlSize(.small)
            }
            if let detailError {
                Text(detailError).font(.callout).foregroundStyle(.critical)
            }
            if selection == "new" {
                ProjectMemoryEditor(path: path, client: client, item: nil, onSaved: reload).id("new")
            } else if let detail, detail.id == selection, !loadingDetail {
                ProjectMemoryEditor(path: path, client: client, item: detail, onSaved: reload)
                    .id("\(detail.id)@\(detail.version)")
            }
        }
        .task(id: listKey) {
            let token = UUID(); loadToken = token
            let filter = filterKey
            let pathChanged = lastPath != nil && lastPath != path
            let filterChanged = lastFilter != filter
            // Reset stale rows synchronously before debouncing so switching paths cannot race detail
            // loads and clicking "Add memory" during a debounce window is not clobbered when it fires.
            if filterChanged {
                page = nil
                pagePath = nil
                detail = nil
                detailError = nil
                loadingDetail = false
                if pathChanged || selection != "new" {
                    selection = nil
                }
                lastFilter = filter
            }
            lastPath = path
            loading = true; error = nil
            defer { if loadToken == token { loading = false } }
            if filterChanged && !query.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, loadToken == token else { return }
            }
            do {
                let value = try await client.memories(path: path, query: query, source: source)
                guard !Task.isCancelled, loadToken == token else { return }
                page = value
                pagePath = path
            } catch { if !Task.isCancelled, loadToken == token { self.error = error.localizedDescription } }
        }
        .task(id: "\(path)\u{0}\(selection ?? "")") {
            detail = nil; detailError = nil; loadingDetail = false
            guard pagePath == path, let item = page?.items.first(where: { $0.id == selection }) else { return }
            loadingDetail = true
            do {
                let value = try await client.detail(path: path, item: item)
                guard !Task.isCancelled else { return }
                detail = value
            } catch { if !Task.isCancelled { detailError = error.localizedDescription } }
            if !Task.isCancelled { loadingDetail = false }
        }
    }

    private func reload() { selection = nil; detail = nil; revision += 1 }

    private func statusColor(_ item: ProjectMemoryItem) -> Color {
        if item.expired { return .caution }
        switch item.state {
        case "approved", "legacy_active": return item.approvedForStartup ? .positive : .info
        case "candidate": return HerdwayProject.memoPier.accent
        default: return .secondary
        }
    }

    private func more() async {
        guard let offset = page?.nextOffset, !loading else { return }
        loading = true; error = nil
        let token = loadToken
        let key = listKey
        do {
            let next = try await client.memories(path: path, query: query, source: source, offset: offset)
            guard !Task.isCancelled, loadToken == token, key == listKey else { return }
            let old = page?.items ?? []
            let ids = Set(old.map(\.id))
            page = ProjectMemoryPage(items: old + next.items.filter { !ids.contains($0.id) },
                                     nextOffset: next.nextOffset, total: next.total, searching: false)
        } catch { if !Task.isCancelled, loadToken == token, key == listKey { self.error = error.localizedDescription } }
        if !Task.isCancelled, loadToken == token, key == listKey { loading = false }
    }
}
