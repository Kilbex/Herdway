import SwiftUI

struct SessionMemoryView: View {
    let session: SessionRecord
    var memoryPath: String? = nil
    var previous: SessionRecord?
    var onExclusionChanged: @MainActor () async -> Void
    @State private var queries: [String: String] = [:]
    @State private var labels = MemoryLabels()
    @State private var error: String?
    @State private var detail: ScopedDetail?
    @State private var selectedReference: ScopedReference?
    @State private var referenceRequest = UUID()
    @State private var notes: [String: String] = [:]
    @State private var corrected: [String: MemoryCall] = [:]
    @State private var correctedFor: InspectionID?
    @State private var loadedScope: String?
    @State private var mutationTask: Task<Void, Never>?
    @State private var pendingMutations = 0
    private struct ScopedReference: Equatable {
        var scope: String
        var ref: String
    }
    private struct ScopedDetail {
        var scope: String
        var item: ProjectMemoryItem
    }
    private struct InspectionID: Equatable {
        var session: String
        var path: String
        var transcript: String
        var started: Date?
        var ended: Date?
        var calls: [MemoryCall]
    }
    private let client: ProjectMemoryClient
    init(session: SessionRecord, memoryPath: String? = nil, previous: SessionRecord? = nil, client: ProjectMemoryClient = ProjectMemoryClient(), onExclusionChanged: @escaping @MainActor () async -> Void = {}) {
        self.session = session; self.memoryPath = memoryPath; self.previous = previous; self.client = client; self.onExclusionChanged = onExclusionChanged
    }
    private var currentScope: String { session.id + "|" + (memoryPath ?? session.projectPath) }
    private var activeReference: String? { selectedReference?.scope == currentScope ? selectedReference?.ref : nil }
    private var activeDetail: ProjectMemoryItem? { detail?.scope == currentScope ? detail?.item : nil }
    private var inspectionID: InspectionID {
        InspectionID(session: session.id, path: memoryPath ?? session.projectPath, transcript: session.transcriptPath,
                     started: session.startedAt, ended: session.endedAt, calls: session.memoryCalls ?? [])
    }
    private var calls: [MemoryCall] {
        let current = correctedFor == inspectionID
        return (session.memoryCalls ?? []).map { current ? corrected[session.id + "|" + $0.id] ?? $0 : $0 }
    }
    private var visible: Bool { session.memoryDelivery?.toolsListed != nil || !calls.isEmpty }
    var body: some View {
        if visible {
            Section("Memory") {
                Text(session.memoryDelivery?.label ?? "Start of session not read").font(.callout)
                Text((session.hostSurface ?? .unknown).title + (session.hostSurface == .unknown ? " · " + (session.hostSurfaceRaw ?? "not recorded") : ""))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(calls) { call in callRow(call) }
                if (session.memoryCallsBeyondCap ?? 0) > 0 {
                    Text("\(Format.count(session.memoryCallsBeyondCap ?? 0, "further call")) \((session.memoryCallsBeyondCap ?? 0) == 1 ? "is" : "are") outside the 50-call detail limit.")
                }
                Toggle("Exclude from memory report", isOn: Binding(get: { labels.excluded.contains(session.id) }, set: { enabled in
                    let target = session, scope = currentScope
                    enqueueMutation {
                        do {
                            let updated = try await MemoryLabelsStore.shared.exclude(target, enabled: enabled)
                            labels = updated
                            await onExclusionChanged()
                        } catch {
                            if loadedScope == scope { self.error = error.localizedDescription }
                        }
                    }
                }))
                .disabled(pendingMutations > 0)
                if let detail = activeDetail {
                    ProjectMemoryEditor(path: detail.projectPath ?? memoryPath ?? session.projectPath, client: client, item: detail, onSaved: { self.detail = nil; selectedReference = nil })
                        .id("\(detail.id)@\(detail.version)")
                }
                if activeReference != nil, activeDetail == nil, error == nil { ProgressView("Opening memory…").controlSize(.small) }
                if let error { Text(error).foregroundStyle(.critical).font(.caption) }
            }
            .onChange(of: currentScope) { _, _ in
                detail = nil
                selectedReference = nil
                error = nil
            }
            .task(id: currentScope + "|" + referenceRequest.uuidString + "|" + (activeReference ?? "")) {
                let scope = currentScope
                guard let ref = activeReference else { return }
                do {
                    let item = try await client.memory(path: memoryPath ?? session.projectPath, reference: ref)
                    guard !Task.isCancelled, selectedReference?.scope == scope, selectedReference?.ref == ref else { return }
                    error = nil; detail = ScopedDetail(scope: scope, item: item)
                } catch { if !Task.isCancelled, selectedReference?.scope == scope { self.error = error.localizedDescription } }
            }
            .task(id: inspectionID) {
                let key = inspectionID, scope = currentScope
                // New calls/results in the same session need fresh queries and cross-checks. Preserve the
                // owner's unfinished annotations and open editor while those background facts change.
                if loadedScope != scope {
                    loadedScope = scope
                    detail = nil; selectedReference = nil; corrected = [:]; correctedFor = nil; queries = [:]; notes = [:]
                }
                error = nil
                await mutationTask?.value
                guard !Task.isCancelled else { return }
                do {
                    let stored = try await MemoryLabelsStore.shared.load()
                    guard !Task.isCancelled else { return }
                    labels = stored
                    for call in session.memoryCalls ?? [] where notes[call.id] == nil {
                        notes[call.id] = stored.labels[MemoryLabels.key(session, call)]?.note ?? ""
                    }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                guard !Task.isCancelled else { return }
                let worker = Task.detached(priority: .utility) { MemoryActivityReader.queries(for: session) }
                let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { queries = value }
                guard !Task.isCancelled else { return }
                do {
                    let check = try await client.crossCheck(path: memoryPath ?? session.projectPath, sessions: [session],
                                                            since: session.startedAt ?? .distantPast, queriesBySession: [session.id: value])
                    if !Task.isCancelled { corrected = check.corrected; correctedFor = key }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
    }
    @ViewBuilder private func callRow(_ call: MemoryCall) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(call.tool).font(.callout.weight(.medium))
                if let at = call.at { Text(at, style: .time).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if let ms = call.durationMs { Text("\(Int(ms)) ms").font(.herdwayMono) }
            }
            if let query = queries[call.id] { Text(query).font(.callout).textSelection(.enabled) }
            Text(call.outcomeLabel).font(.caption).foregroundStyle(.secondary)
            ForEach(call.tool == "pickup" ? [] : call.returned, id: \.self) { ref in
                Button(ref) { detail = nil; error = nil; selectedReference = ScopedReference(scope: currentScope, ref: ref); referenceRequest = UUID() }
                    .buttonStyle(.inlineLink).font(.herdwayMono).accessibilityLabel("Open memory \(ref)")
            }
            if call.tool == "recall" {
                DisclosureGroup("Optional recall feedback") {
                    HStack {
                        labelButton("Helped", "helped", call)
                        labelButton("Not relevant", "notRelevant", call)
                        labelButton("Missed something", "missed", call)
                    }
                    TextField("Optional note", text: Binding(get: { notes[call.id] ?? "" }, set: { notes[call.id] = $0 }))
                        .onSubmit {
                            guard let existing = labels.labels[MemoryLabels.key(session, call)]?.value else { return }
                            let target = session, scope = currentScope, note = notes[call.id]
                            enqueueMutation { await setLabel(existing, call: call, session: target, scope: scope, note: note) }
                        }
                }
            }
        }.padding(.vertical, 4)
    }
    private func labelButton(_ title: String, _ value: String, _ call: MemoryCall) -> some View {
        let selected = labels.labels[MemoryLabels.key(session, call)]?.value == value
        return Button(selected ? "✓ " + title : title) {
            let target = session, scope = currentScope, note = notes[call.id]
            enqueueMutation { await setLabel(selected ? nil : value, call: call, session: target, scope: scope, note: note) }
        }
        .disabled(pendingMutations > 0)
        .accessibilityLabel(title).accessibilityValue(selected ? "Selected" : "Not selected")
    }
    private func enqueueMutation(_ work: @escaping @MainActor () async -> Void) {
        let previous = mutationTask
        pendingMutations += 1
        mutationTask = Task {
            defer { pendingMutations -= 1 }
            await previous?.value
            await work()
        }
    }
    private func setLabel(_ value: String?, call: MemoryCall, session target: SessionRecord, scope: String, note: String?) async {
        do {
            labels = try await MemoryLabelsStore.shared.label(session: target, call: call, value: value, note: note?.isEmpty == false ? note : nil)
        } catch {
            if loadedScope == scope { self.error = error.localizedDescription }
        }
    }
}
