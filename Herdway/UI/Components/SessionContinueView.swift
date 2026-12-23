import SwiftUI

struct SessionContinueButton: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var menuOnly = false
    /// Renders the primary cross-agent handoff action in solid Cobalt (`borderedProminent`) inside detail headers.
    var prominent = false

    private var alternatives: [AgentKind] {
        [.claude, .codex, .antigravity].filter { $0 != session.agent && model.continuationTargetInstalled($0) }
    }

    @ViewBuilder var body: some View {
        if menuOnly {
            if model.continueLocations.entry(session) != nil {
                ForEach(alternatives) { target in choice(target) }
                sameAgent
            }
        } else {
            ZStack {
                if model.continueLocations.entry(session) != nil {
                    HStack(spacing: 4) {
                        if let first = alternatives.first {
                            if prominent {
                                choice(first, trailingArrow: true)
                                    .buttonStyle(.borderedProminent)
                            } else {
                                choice(first)
                                    .buttonStyle(.bordered)
                            }
                            if alternatives.count > 1 || model.continuationTargetInstalled(session.agent) {
                                Menu("Continue options", systemImage: "ellipsis") {
                                    ForEach(Array(alternatives.dropFirst())) { target in choice(target) }
                                    sameAgent
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.bordered)
                            }
                        } else if model.continuationTargetInstalled(session.agent) {
                            if prominent {
                                sameAgent.buttonStyle(.borderedProminent)
                            } else {
                                sameAgent.buttonStyle(.bordered)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
            .task(id: session.id + ":" + String(model.memoryRevision)) { await model.prepareContinuation(session, force: true) }
        }
    }

    private func choice(_ target: AgentKind, trailingArrow: Bool = false) -> some View {
        Button {
            model.offerContinuation(session, target: target)
        } label: {
            if trailingArrow {
                HStack(spacing: 4) {
                    Text("Continue in \(target.displayName)")
                    Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold))
                }
            } else {
                Text("Continue in \(target.displayName)")
            }
        }
        .accessibilityLabel("Continue in \(target.displayName)")
    }

    @ViewBuilder private var sameAgent: some View {
        if model.continuationTargetInstalled(session.agent) {
            Button("Continue in a new \(session.agent.displayName) session") { model.offerContinuation(session, target: session.agent) }
        }
    }
}

struct SessionContinueSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let request: ContinueRequest
    @State private var prompt = ""
    @State private var error: String?
    @State private var launching = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SuiteBadge(project: .memoPier, suffix: "CROSS-AGENT HANDOFF")
            VStack(alignment: .leading, spacing: 3) {
                Text("Continue in \(request.target.displayName)").font(.herdwayPageTitle).tracking(-0.4)
                Text("Start a new terminal session in \(request.session.projectLabel).").font(.callout).foregroundStyle(.secondary)
            }
            TextEditor(text: $prompt)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 110, maxHeight: 160)
                .background(HerdwayTheme.inset, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                        .strokeBorder(HerdwayTheme.border, lineWidth: 1)
                }
                .accessibilityLabel("Continuation prompt")
            HStack {
                Button("Reset") { prompt = SessionContinue.template(source: request.session.agent).replacingOccurrences(of: "{session}", with: request.note) }
                    .buttonStyle(.inlineLink)
                Spacer()
                Text("\(prompt.count)/2,000").font(.herdwayMono).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.critical).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy") { perform(open: false) }.buttonStyle(.bordered)
                Button("Open in Terminal") { perform(open: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }.disabled(launching)
        }
        .padding(24)
        .frame(width: 560)
        .background(HerdwayTheme.canvas)
        .interactiveDismissDisabled(launching)
        .onAppear {
            prompt = SessionContinue.savedTemplate(source: request.session.agent, target: request.target, defaults: Preferences.store)
                .replacingOccurrences(of: "{session}", with: request.note)
        }
    }
    private func perform(open: Bool) {
        error = nil
        do {
            let value = try SessionContinue.clean(prompt)
            try SessionContinue.save(value, note: request.note, source: request.session.agent, target: request.target, defaults: Preferences.store)
            if !open { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string); dismiss(); return }
            launching = true
            Task {
                do { try await model.launchContinuation(request, prompt: value); dismiss() }
                catch { self.error = error.localizedDescription; launching = false }
            }
        } catch { self.error = error.localizedDescription }
    }
}
