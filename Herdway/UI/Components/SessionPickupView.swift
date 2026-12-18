import SwiftUI

struct SessionPickupView: View {
    let session: SessionRecord
    let source: SessionRecord
    var selectSource: () -> Void
    var onMark: @MainActor () -> Void = {}
    @State private var labels = MemoryLabels()
    @State private var error: String?
    @State private var busy = false
    @State private var activeSessionID = ""
    /// The source's last record is its last today, not when this session started: a long session that went on
    /// working, or was resumed, read "0 ms after its last record".
    static func headline(agent: String, started: Date?, sourceEnded: Date?) -> String {
        guard let started, let sourceEnded else { return "Started after \(agent) worked here" }
        if sourceEnded > started { return "Started after \(agent) worked here, which went on working after this session started" }
        return "Started after \(agent) worked here, \(Format.duration(started.timeIntervalSince(sourceEnded))) after its last record"
    }
    var body: some View {
        Section("Earlier work here") {
            Button {
                selectSource()
            } label: {
                Text(Self.headline(agent: source.agent.displayName, started: session.startedAt, sourceEnded: source.endedAt ?? source.startedAt))
            }.buttonStyle(.inlineLink).accessibilityLabel("Open the earlier \(source.agent.displayName) session")
            Text(delivery).font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Optional handoff feedback") {
                HStack {
                    answer("Had to re-explain", value: "reexplained")
                    answer("Did not need to", value: "clean")
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.critical) }
        }
        .onChange(of: session.id, initial: true) { _, id in activeSessionID = id }
        .task(id: session.id) {
            // The inspector keeps this view from one selected session to the next: an earlier one's error is not this one's.
            do {
                let loaded = try await MemoryLabelsStore.shared.load()
                guard !Task.isCancelled else { return }
                labels = loaded
                error = nil
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
    var delivery: String {
        let calls = (session.memoryCalls ?? []).filter { $0.tool == "pickup" }
        // A failed/default lookup can be followed by an explicit successful one.
        // Show the latest note actually read, consistent with report/median counts.
        let call = calls.last { ["found", "stale"].contains($0.outcome) } ?? calls.last
        if let call, ["found", "stale"].contains(call.outcome) {
            let shown = session.memoryDelivery?.pickupLine == true ? "Start-up line shown" : "Start-up line not seen"
            let when = call.at.map { " at " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
            let details = [call.pickupAgent.map { $0 + "’s note" }, call.pickupAgeSeconds.map { Format.duration($0) + " old" }].compactMap { $0 }.joined(separator: ", ")
            return shown + " · pickup called" + when + (details.isEmpty ? "" : " (" + details + ")") + (call.outcome == "stale" ? " · note may be behind" : "")
        }
        if let call {
            let shown = session.memoryDelivery?.pickupLine == true ? "Start-up line shown · " : ""
            let outcome = call.outcome == "none" ? "No work note was available" : call.outcome == "off" ? "Work notes were off" : "Result not measured"
            return shown + "pickup called · " + outcome
        }
        if session.memoryDelivery?.pickupLine == true { return "Start-up line shown · pickup not called" }
        return session.memoryDelivery?.pickupLine == false ? "No work-note start-up line was available" : "Work-note delivery not read"
    }
    private func answer(_ title: String, value: String) -> some View {
        Button {
            guard !busy else { return }
            let target = session
            let nextValue = labels.pickupMarks[target.id] == value ? nil : value
            busy = true
            Task {
                defer { busy = false }
                do {
                    let updated = try await MemoryLabelsStore.shared.markPickup(target, value: nextValue)
                    labels = updated
                    if activeSessionID == target.id {
                        error = nil
                        onMark()
                    }
                } catch {
                    if activeSessionID == target.id { self.error = error.localizedDescription }
                }
            }
        } label: {
            Label(title, systemImage: labels.pickupMarks[session.id] == value ? "checkmark.circle.fill" : "circle")
        }
        .disabled(busy)
        .accessibilityLabel(title).accessibilityValue(labels.pickupMarks[session.id] == value ? "Selected" : "Not selected")
    }
}
