import SwiftUI

struct ProjectMemoryEditor: View {
    let path: String
    let client: ProjectMemoryClient
    let item: ProjectMemoryItem?
    let onSaved: () -> Void
    @State private var summary: String
    @State private var content: String
    @State private var busy = false
    @State private var error: String?
    @State private var evidence: String?

    init(path: String, client: ProjectMemoryClient, item: ProjectMemoryItem?, onSaved: @escaping () -> Void) {
        self.path = path; self.client = client; self.item = item; self.onSaved = onSaved
        _summary = State(initialValue: item?.summary ?? "")
        _content = State(initialValue: item?.content ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Eyebrow(text: item == nil ? "New memory" : "Memory details", tint: HerdwayProject.memoPier.accent)
                Spacer(minLength: 8)
                if let item {
                    Text("Rev \(item.version)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(HerdwayTheme.surface, in: Capsule())
                        .overlay { Capsule().strokeBorder(HerdwayTheme.border, lineWidth: 0.75) }
                }
            }
            if let item {
                Text("Source: \(item.sourceLabel) · \(item.statusLabel) · \(item.scope) · Revision \(item.version)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let expiresAt = item.expiresAt {
                    Label {
                        Text("Expires \(expiresAt, format: .dateTime.year().month().day().hour().minute())")
                            .font(.caption.monospacedDigit())
                    } icon: {
                        Image(systemName: "clock")
                            .font(.caption2)
                    }
                    .foregroundStyle(item.expired ? .caution : .secondary)
                }
                if let reviewer = item.review {
                    Text("Approved by \(ProjectMemoryItem.sourceLabel(reviewer)) · \(Format.count(item.evidenceCount, "evidence reference"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(item.approvedForStartup ? "Approved for session startup." : "Recall only until you approve it for session startup.")
                    .font(.caption)
                    .foregroundStyle(item.approvedForStartup ? HerdwayTheme.positive : .secondary)
                if evidence == nil {
                    Button("View evidence") { Task { await showEvidence(item) } }
                        .buttonStyle(.inlineLink)
                        .font(.caption.weight(.medium))
                        .disabled(busy)
                }
                if let evidence {
                    ScrollView {
                        Text(evidence)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .frame(maxHeight: 160)
                    .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                            .strokeBorder(HerdwayTheme.border, lineWidth: 0.75)
                    }
                }
                if !item.current {
                    Label("A newer revision exists. Reload memories to see it before making changes.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.caution)
                }
            }
            TextField("A useful decision, lesson or fact", text: $summary, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...4)
                .accessibilityLabel("Memory summary")
                .disabled(item?.editable == false || busy)
            HStack {
                Text("Details").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text("\(summary.count)/400 characters")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(summary.count > 400 ? Color.critical : .secondary)
            }
            TextEditor(text: $content)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 100)
                .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        .strokeBorder(HerdwayTheme.border, lineWidth: 0.85)
                }
                .accessibilityLabel("Memory details")
                .disabled(item?.editable == false || busy)
            if let error {
                Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("Reload memories") { onSaved() }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                Spacer()
                if let item, item.current {
                    if item.editable && !item.expired && !item.approvedForStartup {
                        Button("Approve for startup") { Task { await approve(item) } }
                            .buttonStyle(.bordered)
                            .disabled(busy || summary != item.summary || content != item.content)
                    }
                    if ["approved", "legacy_active"].contains(item.state) {
                        Button("Disable memory") { Task { await setEnabled(false) } }
                            .buttonStyle(.bordered)
                            .tint(.critical)
                            .disabled(busy)
                    } else if item.state == "retired", !item.expired {
                        Button("Restore memory") { Task { await setEnabled(true) } }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                    }
                }
                if item?.editable != false {
                    Button(item == nil ? "Save memory" : "Save changes") { Task { await save() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || summary.count > 400 || content.utf8.count > 32_768)
                }
                if busy { ProgressView().controlSize(.small) }
            }
            .controlSize(.small)
        }
        .herdwayWell(radius: Metrics.tileRadius, padding: 14)
    }

    private func save() async {
        busy = true; error = nil
        defer { busy = false }
        do { try await client.save(path: path, item: item, summary: summary, content: content); onSaved() }
        catch { self.error = error.localizedDescription }
    }

    private func approve(_ item: ProjectMemoryItem) async {
        busy = true; error = nil
        defer { busy = false }
        do { try await client.approve(path: path, item: item); onSaved() }
        catch { self.error = error.localizedDescription }
    }

    private func setEnabled(_ enabled: Bool) async {
        guard let item else { return }
        busy = true; error = nil
        defer { busy = false }
        do { try await client.setMemoryEnabled(path: path, item: item, enabled: enabled); onSaved() }
        catch { self.error = error.localizedDescription }
    }

    private func showEvidence(_ item: ProjectMemoryItem) async {
        busy = true; error = nil
        defer { busy = false }
        do { evidence = try await client.evidence(path: path, item: item) }
        catch { self.error = error.localizedDescription }
    }
}
