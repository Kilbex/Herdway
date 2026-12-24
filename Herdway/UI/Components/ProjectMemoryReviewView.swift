import MemoPierKit
import SwiftUI

struct ProjectMemoryReviewView: View {
    let path: String
    let client: ProjectMemoryClient
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: MemoryReviewSnapshot?
    @State private var selected: String?
    @State private var choices: [String: String] = [:]
    @State private var history: [ChoiceChange] = []
    @State private var preview: MemoryJSON = .object([:])
    @State private var previewKey: [String] = []
    @State private var showingDetails = false
    @State private var details: String?
    @State private var detailsError: String?
    @State private var loadingDetails = false
    @State private var busy = false
    @State private var error: String?
    @State private var result: String?
    @State private var openedAt = Date()
    @State private var appliedDecisions = 0
    @State private var timeRecorded = false
    private struct ChoiceChange { var ref: String; var previous: String? }
    private var choiceKey: [String] { choices.keys.sorted().map { $0 + "=" + choices[$0]! } }
    private var selectedItem: MemoryReviewItem? { snapshot?.items.first { $0.ref == selected } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    SuiteBadge(project: .memoPier, suffix: "Startup review")
                    Text("Review Project Memory")
                        .font(.herdwayPageTitle)
                        .tracking(-0.5)
                }
                Spacer()
                Text(Format.count(choices.count, "decision") + " ready")
                    .font(.herdwayMono)
                    .foregroundStyle(choices.isEmpty ? Color.secondary : HerdwayProject.memoPier.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        choices.isEmpty ? HerdwayTheme.inset : HerdwayProject.memoPier.accent.opacity(0.12),
                        in: Capsule()
                    )
                    .overlay {
                        Capsule().strokeBorder(
                            choices.isEmpty ? HerdwayTheme.border : HerdwayProject.memoPier.accent.opacity(0.32),
                            lineWidth: 0.75
                        )
                    }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                HSplitView {
                    queue.frame(minWidth: 340, idealWidth: 470)
                    startup.frame(minWidth: 300, idealWidth: 410)
                }
                if let error {
                    Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                }
                if let result {
                    Text(result).font(.callout).foregroundStyle(.positive).textSelection(.enabled)
                }
                let hasItems = !(snapshot?.items.isEmpty ?? true)
                HStack(spacing: 6) {
                    Button("Previous memory", systemImage: "chevron.up") { move(-1) }
                        .keyboardShortcut(.upArrow, modifiers: []).labelStyle(.iconOnly)
                        .disabled(!hasItems)
                    Button("Next memory", systemImage: "chevron.down") { move(1) }
                        .keyboardShortcut(.downArrow, modifiers: []).labelStyle(.iconOnly)
                        .disabled(!hasItems)
                    Button("Approve for start-up (A)") { choose("approve_startup") }
                        .keyboardShortcut("a", modifiers: [])
                        .disabled(selectedItem == nil)
                    Button("Keep for recall (K)") { choose("keep_recall_only") }
                        .keyboardShortcut("k", modifiers: [])
                        .disabled(selectedItem == nil)
                    Button("Disable (D)") { choose("disable") }
                        .keyboardShortcut("d", modifiers: [])
                        .disabled(selectedItem == nil)
                    Button("Details (Space)") { showingDetails.toggle() }
                        .keyboardShortcut(.space, modifiers: [])
                        .disabled(selectedItem == nil)
                    Button("Undo") { undo() }
                        .keyboardShortcut("z", modifiers: .command)
                        .disabled(history.isEmpty)
                    Spacer(minLength: 0)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busy)
                .herdwayWell(radius: Metrics.tileRadius, padding: 8)
            }
            .padding(20)

            Divider()

            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { Task { await finish() } }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button("Apply") { Task { await apply() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || choices.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(minWidth: 800, idealWidth: 1020, minHeight: 600, idealHeight: 710)
        .background(HerdwayTheme.canvas)
        .interactiveDismissDisabled(busy)
        .task { await load() }
        .task(id: choiceKey) {
            guard snapshot != nil else { return }
            let key = choiceKey, pending = choices
            do {
                try await Task.sleep(for: .milliseconds(90))
                let value = try await client.startupPreview(path: path, choices: pending)
                if !Task.isCancelled { preview = value; previewKey = key }
            } catch is CancellationError {} catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task(id: showingDetails ? selected : nil) { await loadDetails() }
        .onDisappear { Task { try? await recordTime() } }
    }
    private var queue: some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: "Needs a decision", tint: .secondary)
            List(selection: $selected) {
                let reasons = ["approval_removed", "agent_saved", "claude_note_changed", "often_returned", "never_returned"]
                ForEach(reasons, id: \.self) { reason in
                    let items = snapshot?.items.filter { $0.reason == reason } ?? []
                    if let first = items.first {
                        Section(first.reasonLabel) {
                            ForEach(items) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.statement).font(.callout).lineLimit(3)
                                    Text("\(item.kind) · \(ProjectMemoryItem.sourceLabel(item.author)) · \(item.recorded.formatted(date: .abbreviated, time: .omitted)) · returned \(Format.count(item.returned, "time"))")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    if let action = choices[item.ref] {
                                        Text(actionLabel(action))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(actionTint(action))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(actionTint(action).opacity(0.11), in: Capsule())
                                    }
                                }.padding(.vertical, 4).tag(item.ref)
                            }
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                    .strokeBorder(HerdwayTheme.border, lineWidth: 0.85)
                    .allowsHitTesting(false)
            }
            .accessibilityLabel("Memories needing review; use arrow keys to move")
            if snapshot?.items.isEmpty == true {
                Text("No memories need a decision.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if showingDetails {
                ScrollView {
                    if let details {
                        Text(details)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let detailsError {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(detailsError)
                                .font(.caption)
                                .foregroundStyle(.critical)
                                .textSelection(.enabled)
                            Button("Try again") { Task { await loadDetails() } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if loadingDetails {
                        Text("Reading details…")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxHeight: 170)
                .herdwayWell(radius: Metrics.tileRadius, padding: 10)
            }
        }
        .padding(.trailing, 10)
    }
    private var startup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Eyebrow(text: "What agents see at session start", tint: HerdwayProject.memoPier.accent)
                Spacer()
                if previewKey != choiceKey {
                    Text("Updating preview…").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("\(Int(preview["lines_used"]?.number ?? 0)) of 5 lines · \(Int(preview["units_used"]?.number ?? 0)) of 1,200")
                .font(.herdwayMono)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Start-up capacity")
            let rawUnits = preview["units_used"]?.number ?? 0
            let clampedUnits = rawUnits.isFinite ? min(1200, max(0, rawUnits)) : 0
            let previewText = preview["text"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                ?? "No owner-approved highlights fit in the start-up digest. Agents still receive the memory usage guidance."
            ProgressView(value: clampedUnits, total: 1200)
                .tint(HerdwayProject.memoPier.accent)
                .accessibilityLabel("Start-up text size")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(previewText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    let omitted = preview["omitted"]?.array ?? []
                    if !omitted.isEmpty {
                        Divider()
                        Text("Approved highlights left out").font(.caption.weight(.semibold))
                        ForEach(Array(omitted.enumerated()), id: \.offset) { _, item in
                            Text("\(item["ref"]?.string ?? "") · \(item["reason"]?.string ?? "capacity")")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(WorkspaceSurface(radius: Metrics.tileRadius))
        }
        .padding(.leading, 12)
    }
    private func actionTint(_ action: String) -> Color {
        action == "approve_startup" ? HerdwayTheme.positive : action == "disable" ? HerdwayTheme.critical : HerdwayTheme.info
    }
    private func recordTime() async throws {
        guard !timeRecorded, let projectID = snapshot?.projectID else { return }
        timeRecorded = true
        do { try await MemoryLabelsStore.shared.review(project: projectID, seconds: max(0, Date().timeIntervalSince(openedAt)), decisions: appliedDecisions) }
        catch { timeRecorded = false; throw error }
    }
    private func finish() async {
        busy = true
        try? await recordTime()
        busy = false
        dismiss()
    }
    private func move(_ step: Int) {
        guard let items = snapshot?.items, !items.isEmpty else { return }
        selected = Self.nextSelection(refs: items.map(\.ref), current: selected, step: step)
    }
    nonisolated static func nextSelection(refs: [String], current: String?, step: Int) -> String? {
        guard !refs.isEmpty else { return nil }
        guard let index = refs.firstIndex(where: { $0 == current }) else {
            return step < 0 ? refs.last : refs.first
        }
        return refs[min(refs.count - 1, max(0, index + step))]
    }
    private func actionLabel(_ action: String) -> String {
        action == "approve_startup" ? "Approve for start-up" : action == "disable" ? "Disable" : "Keep for recall only"
    }
    private func choose(_ action: String) {
        guard let selected, choices.count < 100 || choices[selected] != nil else { error = "Apply these 100 decisions before choosing more."; return }
        history.append(.init(ref: selected, previous: choices[selected])); choices[selected] = action
    }
    private func undo() { if let last = history.popLast() { choices[last.ref] = last.previous; selected = last.ref } }
    private func load() async {
        busy = true; defer { busy = false }
        do {
            let value = try await client.reviewQueue(path: path)
            if !Task.isCancelled {
                error = nil
                snapshot = value; preview = value.startup; previewKey = choiceKey
                if !value.items.contains(where: { $0.ref == selected }) { selected = value.items.first?.ref }
            }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
    private func apply() async {
        busy = true; error = nil
        do {
            let applied = try await client.applyReview(path: path, choices: choices)
            let results = applied["items"]?.array ?? []
            let count = results.filter { $0["ok"] == .bool(true) }.count
            appliedDecisions += count
            let failures = results.filter { $0["ok"] != .bool(true) }.map { "\($0["ref"]?.string ?? ""): \($0["error"]?["message"]?.string ?? "Review again")" }
            let capacity = results.filter { $0["warning"] == .string("beyond_startup_capacity") }.count
            result = "Applied \(Format.count(count, "decision"))." + (capacity > 0 ? " \(Format.count(capacity, "approved memory", "approved memories")) \(capacity == 1 ? "is" : "are") beyond start-up capacity." : "")
            for item in results { if let ref = item["ref"]?.string { choices.removeValue(forKey: ref) } }
            history = []; busy = false
            await load()
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        } catch { self.error = error.localizedDescription; busy = false }
    }
    private func loadDetails() async {
        guard showingDetails, let selected else { return }
        details = nil
        detailsError = nil
        loadingDetails = true
        defer { loadingDetails = false }
        do {
            let item = try await client.memory(path: path, reference: selected)
            let evidence = try await client.evidence(path: path, item: item)
            if !Task.isCancelled, self.selected == selected { details = item.summary + "\n\n" + item.content + "\n\n" + evidence }
        } catch {
            if !Task.isCancelled, self.selected == selected {
                detailsError = error.localizedDescription
                self.error = error.localizedDescription
            }
        }
    }
}
