import AppKit
import MemoPierKit
import SwiftUI

struct ProjectMemorySetupView: View {
    let path: String
    let client: ProjectMemoryClient
    let installedAgents: [AgentHost]
    let autoPreview: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var agent: AgentHost
    @State private var didAutoPreview = false
    @State private var disconnect = false
    @State private var digestHook = true
    @State private var plan: MemoryConnectionPlan?
    @State private var receipt: String?
    @State private var receiptAgent: AgentHost?
    @State private var steps: String?
    @State private var busy = false
    @State private var message: String?
    @State private var error: String?

    init(path: String, client: ProjectMemoryClient, installedAgents: [AgentHost] = AgentHost.allCases,
         autoPreview: Bool = false) {
        self.path = path
        self.client = client
        self.installedAgents = installedAgents
        self.autoPreview = autoPreview
        _agent = State(initialValue: installedAgents.first ?? .claudeCode)
    }

    private var agents: [AgentHost] {
        disconnect ? AgentHost.allCases : installedAgents
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                SuiteBadge(project: .memoPier, suffix: "Agent connections")
                Text("Connect your agents")
                    .font(.herdwayPageTitle)
                    .tracking(-0.5)
                Text("One connection per agent serves Work Notes across your folders and any Project Memory you enable. Review the changes before applying them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Picker("Agent", selection: $agent) {
                            ForEach(agents, id: \.self) { host in Text(host.displayName).tag(host) }
                        }.frame(maxWidth: 250)
                        Picker("Action", selection: $disconnect) {
                            Text("Connect / update").tag(false)
                            Text("Disconnect").tag(true)
                        }.frame(maxWidth: 250)
                    }
                    .disabled(busy)
                    .onChange(of: agents, initial: true) { if !agents.contains(agent), let first = agents.first { agent = first } }
                    .onChange(of: agent) { plan = nil; receipt = nil; receiptAgent = nil; message = nil; error = nil }
                    .onChange(of: disconnect) { plan = nil; message = nil; error = nil }

                    if agent != .claudeCode && !disconnect {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Install startup digest hook", isOn: $digestHook)
                                .disabled(busy)
                                .onChange(of: digestHook) { plan = nil; message = nil; error = nil }
                            Text(agent == .codex ? "After applying, review and trust this hook in Codex /hooks or Desktop Settings > Hooks." : "Start a new conversation after applying the hook.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .herdwayCard(radius: Metrics.cardRadius, padding: 14)

                if let error {
                    Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                }
                if let message {
                    Text(message).font(.callout).foregroundStyle(.positive).textSelection(.enabled)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let plan {
                            ForEach(plan.warnings, id: \.self) {
                                Label($0, systemImage: "exclamationmark.triangle")
                                    .font(.callout)
                                    .foregroundStyle(.caution)
                            }
                            Text(plan.preview)
                                .font(.herdwayMono)
                                .textSelection(.enabled)
                        } else {
                            Text("Preview shows the settings file and exact changes. Conflicting entries must be resolved before applying.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        if let steps {
                            Divider()
                            Text(steps)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .herdwayWell(radius: Metrics.tileRadius, padding: 12)

                Button(steps == nil ? "Show manual setup and optional digest hook" : "Hide manual setup") {
                    if steps != nil { steps = nil }
                    else { Task { await manualSteps() } }
                }
                .buttonStyle(.inlineLink)
                .font(.caption.weight(.medium))
                .disabled(busy)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack(spacing: 10) {
                Button("Preview changes") { Task { await preview() } }
                    .buttonStyle(.bordered)
                    .disabled(!agents.contains(agent))
                if let plan, plan.hasChanges {
                    Button("Apply changes") { Task { await apply(plan) } }
                        .buttonStyle(.borderedProminent)
                }
                if let receipt, receiptAgent == agent {
                    Button("Undo last change") { Task { await undo(receipt) } }
                        .buttonStyle(.bordered)
                }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            }
            .disabled(busy)
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 700, height: 570)
        .background(HerdwayTheme.canvas)
        .interactiveDismissDisabled(busy)
        .accessibilityIdentifier("project-memory-connection-setup")
        .task(id: agent) {
            let requestedAgent = agent
            if autoPreview && !didAutoPreview && agents.contains(agent) {
                didAutoPreview = true
                await preview()
            }
            guard !Task.isCancelled else { return }
            do {
                let value = try await client.lastConnectionReceipt(agent: requestedAgent)
                if !Task.isCancelled && agent == requestedAgent { receipt = value; receiptAgent = requestedAgent }
            } catch { if !Task.isCancelled, agent == requestedAgent { self.error = error.localizedDescription } }
        }
    }

    private func preview() async {
        busy = true; error = nil; message = nil; plan = nil
        defer { busy = false }
        let requestedAgent = agent
        do {
            let proposal = try await client.connectionPreview(path: path, agent: requestedAgent, disconnect: disconnect,
                                                              digestHook: requestedAgent != .claudeCode && digestHook)
            guard !Task.isCancelled, agent == requestedAgent else { return }
            plan = proposal
        } catch { if !Task.isCancelled, agent == requestedAgent { self.error = error.localizedDescription } }
    }

    private func apply(_ proposal: MemoryConnectionPlan) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            receipt = try await client.applyConnection(proposal)
            receiptAgent = proposal.agent
            plan = nil
            message = "Settings saved. Restart the agent in your working folder, then Recheck its status."
        } catch { self.error = error.localizedDescription; plan = nil }
    }

    private func undo(_ receipt: String) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            try await client.undoConnection(receipt)
            self.receipt = nil; receiptAgent = nil; plan = nil
            message = "Previous settings restored. Restart the agent to use them."
        } catch { self.error = error.localizedDescription }
    }

    private func manualSteps() async {
        busy = true; error = nil
        defer { busy = false }
        do { steps = try await client.connectionSteps(path: path) }
        catch { self.error = error.localizedDescription }
    }
}
