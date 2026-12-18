import SwiftUI

/// Keep action ink and bezel in the same appearance. Native grouped Form controls can otherwise retain
/// a light bezel while inheriting a dark presentation's light foreground.
struct CapabilityActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(configuration: configuration)
    }

    private struct ActionButtonBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
            let fill: Color = configuration.isPressed ? HerdwayTheme.inset : (hovered && isEnabled ? HerdwayTheme.surfaceHover : HerdwayTheme.surface)
            configuration.label
                .font(.callout.weight(.medium))
                .foregroundStyle(isEnabled ? HerdwayTheme.inkPrimary : Color.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4.5)
                .background(shape.fill(fill))
                .overlay(shape.strokeBorder(HerdwayTheme.border, lineWidth: contrast == .increased ? 1.25 : 0.85))
                .opacity(isEnabled ? 1 : 0.52)
                .contentShape(shape)
                .onHover { hovered = $0 }
        }
    }
}

enum NativeCapability {
    enum Operation { case settings, mcp, skill, plugin, hook, agent, rules }
    enum Place: String { case terminal = "Terminal", interactive = "In the agent", settings = "Settings" }
    struct Recipe: Hashable { var place: Place; var text: String }
    static func routes(_ agent: AgentKind, operation: Operation, name: String?, path: String?, enabled: Bool?) -> [Recipe] {
        let word = name.flatMap { !$0.isEmpty && !$0.hasPrefix("-") && !$0.contains(where: \.isNewline) ? Shell.quote($0) : nil }
        let slashName = name.flatMap { $0.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_:-]*$"#, options: .regularExpression) == nil ? nil : $0 }
        switch (agent, operation) {
        case (.antigravity, .mcp):
            var result = [Recipe(place: .terminal, text: "agy mcp list")]
            if let word, let enabled { result.append(Recipe(place: .terminal, text: "agy mcp \(enabled ? "disable" : "enable") \(word)")) }
            return result
        case (.antigravity, .plugin):
            var result = [Recipe(place: .terminal, text: "agy plugin list")]
            if let path, path.hasPrefix("/") { result.append(Recipe(place: .terminal, text: "agy plugin validate " + Shell.quote(path))) }
            if let word, let enabled { result.append(Recipe(place: .terminal, text: "agy plugin \(enabled ? "disable" : "enable") \(word)")) }
            return result
        case (.antigravity, .agent): return [.init(place: .terminal, text: "agy agent")]
        case (.antigravity, .skill):
            return [.init(place: .settings, text: "Antigravity Settings ▸ Customizations")] + (slashName.map { [.init(place: .interactive, text: "/" + $0)] } ?? [])
        case (.antigravity, _): return [.init(place: .settings, text: "Antigravity Settings ▸ Customizations")]
        case (.claude, .mcp), (.codex, .mcp): return [.init(place: .terminal, text: agent.cliName + " mcp list"), .init(place: .interactive, text: "/mcp")]
        case (.claude, .skill): return [.init(place: .interactive, text: slashName.map { "/" + $0 } ?? "/skills")]
        case (.claude, .hook), (.codex, .hook): return [.init(place: .interactive, text: "/hooks")]
        case (.claude, .plugin): return [.init(place: .interactive, text: "/plugin")]
        case (.claude, .agent): return [.init(place: .interactive, text: "/agents")]
        case (.claude, _): return [.init(place: .interactive, text: "/config")]
        case (.codex, .skill): return [.init(place: .interactive, text: "/skills")]
        case (.codex, _): return [.init(place: .interactive, text: "/status")]
        case (.cursor, .mcp): return [.init(place: .settings, text: "Cursor Settings ▸ Tools & MCP")]
        case (.cursor, _): return [.init(place: .settings, text: "Cursor Settings ▸ Rules, Skills, Subagents")]
        case (.copilot, .skill): return [.init(place: .interactive, text: slashName.map { "/skills info " + $0 } ?? "/skills list"), .init(place: .interactive, text: "/skills reload")]
        case (.copilot, .mcp): return [.init(place: .interactive, text: slashName.map { "/mcp show " + $0 } ?? "/mcp show")]
        case (.copilot, _): return [.init(place: .interactive, text: "/help")]
        case (.opencode, .mcp):
            return [.init(place: .terminal, text: "opencode mcp list")] + (word.map { [.init(place: .terminal, text: "opencode mcp auth " + $0)] } ?? [])
        case (.opencode, _): return [.init(place: .terminal, text: "opencode debug config")]
        }
    }
}

/// Specific native fallbacks when Herdway has no qualified writer. Opening documentation runs no command.
struct CapabilityManagementActions: View {
    @EnvironmentObject private var model: AppModel
    let agent: AgentKind
    let sourceFile: String?
    let sourceKey: String?
    let scope: ConfigScope
    let projectPath: String?
    var operation: NativeCapability.Operation = .settings
    var subject: String? = nil
    var assetPath: String? = nil
    var enabled: Bool? = nil

    private var editableSource: String? {
        guard let sourceFile, !sourceFile.contains("/plugins/cache/"), !sourceFile.contains("/managed-settings") else { return nil }
        return sourceFile
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(agent.displayName) · \(scope.displayName)" + (projectPath.map { " · \(FS.abbreviate($0))" } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
            if let sourceKey { Text(sourceKey).font(.herdwayMono).textSelection(.enabled) }
            ForEach(NativeCapability.routes(agent, operation: operation, name: subject, path: assetPath ?? sourceFile, enabled: enabled), id: \.self) { recipe in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(recipe.place.rawValue).foregroundStyle(.secondary)
                    Text(recipe.text).font(.herdwayMono).textSelection(.enabled)
                    if recipe.place != .settings {
                        Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(recipe.text, forType: .string) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless)
                            .foregroundStyle(HerdwayTheme.accentText)
                            .accessibilityLabel("Copy " + recipe.text)
                    }
                }.font(.caption)
            }
            HStack(spacing: 10) {
                if let source = editableSource {
                    Button("Open configuration") {
                        if FS.exists(URL(fileURLWithPath: source)) { model.openInEditor(source) }
                        else { model.reveal(source) }
                    }
                    .help(source)
                }
                Link("\(agent.displayName) settings guide", destination: Self.managementURL(agent))
                    .foregroundStyle(HerdwayTheme.accentText)
            }
            .controlSize(.small)
            Text(VerifiedVersions.nativeRouteEvidence(for: agent) + " Rescan Herdway after changing the host configuration.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    static func managementURL(_ agent: AgentKind) -> URL {
        let address: String = switch agent {
        case .claude: "https://code.claude.com/docs/en/settings"
        case .codex: "https://developers.openai.com/codex/config-basic/"
        case .cursor: "https://cursor.com/help/customization/mcp"
        case .opencode: "https://opencode.ai/docs/config/"
        case .copilot: "https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-mcp-servers"
        case .antigravity: "https://antigravity.google/docs/mcp"
        }
        return URL(string: address)!
    }
}

/// The persisted result of the most recent change to this capability, with the existing journal's Undo.
struct CapabilityChangeFeedback: View {
    @EnvironmentObject private var model: AppModel
    let agent: AgentKind
    var subjectID: String? = nil

    private func matches(_ receipt: CapabilityChangeReceipt) -> Bool {
        receipt.change.agent == agent && (subjectID == nil || receipt.change.subjectIDs.contains(subjectID!))
    }
    private var receipt: CapabilityChangeReceipt? {
        if let current = model.capabilityChangeReceipt, matches(current) { return current }
        return model.fixRecords.compactMap(\.capabilityReceipt).first(where: matches)
    }
    var body: some View {
        if let receipt {
            let positive = receipt.result == .updated || receipt.result == .restored
            VStack(alignment: .leading, spacing: 6) {
                Label(receipt.result.rawValue, systemImage: positive ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(positive ? Color.positive : Color.caution)
                Text(receipt.detail).font(.caption).fixedSize(horizontal: false, vertical: true)
                Text("\(receipt.change.scopeText) · \(Format.date(receipt.checkedAt))")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                Text(receipt.change.reloadInstruction).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let id = receipt.recordID, let record = model.fixRecords.first(where: { $0.id == id }), record.undoneAt == nil {
                    Button("Undo configuration change") { Task { await model.undo(record) } }.controlSize(.small)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}
