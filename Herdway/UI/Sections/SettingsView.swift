import SwiftUI

enum SettingsTab: String, Hashable, CaseIterable { case general, bench, diagnostics, backups, suite }

enum GeneralPane: String, CaseIterable {
    case workspace = "Workspace"
    case scans = "Scans"
    case notifications = "Notifications"
    case notes = "Work notes"

    var title: String { HerdwayL10n.string(rawValue) }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            GeneralSettings(prefs: model.preferences)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)

            ServerSettings(prefs: model.preferences)
                .tabItem { Label("MCPTare", systemImage: HerdwayProject.mcpTare.symbol) }
                .tag(SettingsTab.bench)

            DiagnosticsTab()
                .tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg.rectangle") }
                .tag(SettingsTab.diagnostics)

            BackupsTab()
                .tabItem { Label("Backups", systemImage: "arrow.uturn.backward") }
                .tag(SettingsTab.backups)

            SuiteSettingsTab()
                .tabItem { Label("Suite", systemImage: "square.grid.2x2") }
                .tag(SettingsTab.suite)
        }
        .scrollContentBackground(.hidden)
        .frame(width: 640, height: 580)
        .background(HerdwayTheme.canvas)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var prefs: Preferences
    var body: some View {
        VStack(spacing: 0) {
            Picker("General settings", selection: $model.generalPane) {
                ForEach(GeneralPane.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 20).padding(.top, 16)

            Form {
                switch model.generalPane {
                case .workspace: workspace
                case .scans: scans
                case .notifications: notifications
                case .notes: notes
                }
            }
            .formStyle(.grouped)
            .id(model.generalPane)
        }
        .task { await model.refreshSystemStates() }
    }

    private var loginUnavailable: Bool {
        if case .unavailable = model.loginItemState { return true }
        return false
    }

    @ViewBuilder private var workspace: some View {
        Section("Language") {
            Picker("Display language", selection: Binding(
                get: { prefs.appLanguageSelection },
                set: { model.applyLanguageSelection($0) })) {
                ForEach(AppLanguageSelection.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            hint("Applies across Herdway, MCPTare, QuotaPier, and MemoPier. Standard macOS menu bar items update after reopening Herdway.")
        }

        Section("Startup") {
            Toggle("Open Herdway at login", isOn: Binding(
                get: { model.loginItemState == .on || model.loginItemState == .requiresApproval },
                set: { model.setLoginItem($0) }))
                .disabled(loginUnavailable)
            Text(model.loginItemMessage ?? LoginItemCopy.line(model.loginItemState))
                .font(.caption).foregroundStyle(model.loginItemMessage == nil ? Color.secondary : Color.caution)
                .fixedSize(horizontal: false, vertical: true)
            if model.loginItemState == .requiresApproval {
                Button("Open Login Items & Extensions…") { LoginItem.openSystemSettings() }
            }
            Toggle("Show the quick start guide on Overview", isOn: $prefs.showQuickStart)
        }

        Section("Menu bar") {
            Toggle("Keep Herdway in the menu bar when I press ⌘Q", isOn: Binding(
                get: { prefs.keepOnQuit ?? false }, set: { prefs.keepOnQuit = $0 }))
            Toggle("Show remaining quota beside the icon", isOn: $prefs.showMenuBarQuota)
            Picker("Quota display", selection: $prefs.menuBarStyle) {
                ForEach(MenuBarStyle.allCases) { style in Text("\(style.title) — \(style.example)").tag(style) }
            }
            .disabled(!prefs.showMenuBarQuota)
            .onChange(of: prefs.menuBarStyle) { model.refreshMenuQuota() }
            if prefs.showMenuBarQuota {
                if prefs.menuBarStyle == .detailed {
                    hint("macOS may hide the longer title if space is limited.")
                }
                if model.menuQuota.isEmpty {
                    hint("The ring and title appear when an agent records a usage limit.")
                } else {
                    LabeledContent("Current reading", value: model.menuQuota.title)
                        .monospacedDigit()
                        .textSelection(.enabled)
                }
            }
            DisclosureGroup("How the menu bar works") {
                hint("Closing the window keeps Herdway running. Use the menu bar icon to reopen or quit Herdway.")
                hint("The ring turns amber when quota runs low and red when nearly gone. After 30 minutes, or if the reading has no timestamp, the title says cached and the ring stops showing a balance.")
            }
        }

        Section("Files") {
            Picker("Open files with", selection: $prefs.externalEditor) {
                Text("Default app").tag("default")
                Text("VS Code").tag("vscode")
                Text("Cursor").tag("cursor")
                Text("Zed").tag("zed")
                Text("Xcode").tag("xcode")
            }
            Button("Backups and undo…") { model.settingsTab = .backups }
        }

        Section("Updates") {
            if case .feed = UpdateChecker.shared.address {
                Toggle("Check for updates weekly", isOn: Binding(
                    get: { prefs.weeklyUpdateChecks == true },
                    set: { model.updateSchedule.choose(weekly: $0) }))
            }
            HStack(alignment: .firstTextBaseline) {
                hint(UpdateCheckCopy.settingsLine(UpdateChecker.shared.address))
                Spacer(minLength: 8)
                Button("Check for updates…") {
                    openWindow(id: HerdwayWindow.updates)
                    UpdateChecker.shared.check()
                }
            }
        }
    }

    @ViewBuilder private var scans: some View {
        Section("Session history") {
            Stepper("Index the last \(prefs.sessionHistoryDays) days", value: $prefs.sessionHistoryDays, in: 7...365, step: 7)
                .onChange(of: prefs.sessionHistoryDays) { model.scanSettingChanged() }
            hint("Older transcripts are skipped. A longer history takes more time to scan.")
            Toggle("Estimate costs using API rates", isOn: $prefs.showEstimatedCosts)
            Toggle("Include temporary folders as projects", isOn: $prefs.includeTemporaryProjects)
                .onChange(of: prefs.includeTemporaryProjects) { model.scanSettingChanged() }
        }
        Section("Changed files") {
            Toggle(HandoffCopy.settingsToggle, isOn: $prefs.checkGitForEdits)
                .onChange(of: prefs.checkGitForEdits) { model.scanSettingChanged() }
            Text(.init(HandoffCopy.settingsCaption)).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Section("Refresh") {
            Toggle("Rescan when agent settings change", isOn: $prefs.autoRefreshOnFileChange)
            Stepper("Check running agents every \(Int(prefs.runtimeSampleInterval)) s", value: $prefs.runtimeSampleInterval, in: 1...30)
            let idle = ProcessMonitor.periodicInterval(preferred: prefs.runtimeSampleInterval, hasAgentProcesses: false)
            hint("When no agents are running, Herdway checks every \(Int(idle)) seconds.")
            if AntigravityQuota.executable(for: model.inventory.agentStatus(.antigravity)) != nil {
                Toggle("Refresh Antigravity quota on agent activity", isOn: $prefs.autoRefreshAntigravityQuota)
                hint("Herdway runs agy’s /usage check at most every 15 minutes when an Antigravity turn finishes, another agent hits a limit, or you open Overview or the menu bar panel. This contacts the provider without using a model turn. Herdway never polls while idle.")
            }
        }
        Section("Claude Code") {
            Picker("Default context window", selection: $prefs.claudeContextWindow) {
                Text("200K").tag(200_000)
                Text("500K").tag(500_000)
                Text("1M").tag(1_000_000)
            }
            .onChange(of: prefs.claudeContextWindow) { model.scanSettingChanged() }
            hint("Herdway uses this size to estimate the skill listing budget unless the model name includes [1m].")
        }
    }

    @ViewBuilder private var notifications: some View {
        Section("macOS permission") {
            hint(model.noticeAuthorization.settingsLine)
            if model.noticeAuthorization == .denied {
                Button("Open notification settings…") { SystemNoticeDelivery.openSystemSettings() }
            }
        }
        Section("Live session notices") {
            Toggle("Notify me when an agent is waiting for me", isOn: $prefs.notifyLiveWaiting)
            Toggle("Notify me when a long turn finishes", isOn: $prefs.notifyLiveFinished)
            Picker("Minimum turn length", selection: $prefs.liveFinishedMinutes) {
                ForEach(SettingsCopy.turnChoices(including: prefs.liveFinishedMinutes), id: \.self) { minutes in
                    Text("\(minutes) min").tag(minutes)
                }
            }
            .disabled(!prefs.notifyLiveFinished)
            DisclosureGroup("When session notices appear") { hint(SettingsCopy.liveNotices) }
            Toggle("Focus the first waiting session with ⌃⌥⌘G",
                   isOn: Binding(get: { prefs.globalLiveShortcut }, set: model.setLiveShortcut))
            if let message = model.shortcutIssue { hint(message) }
        }
        Section {
            Toggle("Notify me when quota runs low and when it resets", isOn: $prefs.notifyQuota)
                .onChange(of: prefs.notifyQuota) {
                    Task { await model.quotaNoticePreferenceChanged() }
                }
            hint(SettingsCopy.notices)
        } header: {
            SuiteBadge(project: .quotaPier, suffix: "Quota notices")
        }
    }

    @ViewBuilder private var notes: some View {
        Section {
            GlobalWorkNotesView(client: model.projectMemoryClient)
        } header: {
            SuiteBadge(project: .memoPier, suffix: "Work notes")
        }
        Section("Project memory") {
            HStack {
                hint("Choose a project to review its notes and manage what agents can read at startup.")
                Spacer(minLength: 12)
                Button("Open projects") {
                    model.openProjectMemory()
                    openWindow(id: HerdwayWindow.main)
                }
            }
        }
    }

    private func hint(_ key: LocalizedStringKey) -> some View {
        Text(key).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func hint(_ text: String) -> some View {
        Text(HerdwayL10n.string(text)).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ServerSettings: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var prefs: Preferences

    var body: some View {
        Form {
            Section {
                Toggle("Check eligible local servers after scans", isOn: $prefs.autoBenchStdio)
                    .disabled(!prefs.firstLaunchDone)
                Text(prefs.firstLaunchDone
                     ? "Automatic checks cover personal stdio servers and enabled servers in folders trusted by Claude Code or Codex. Other project servers require individual approval. Remote servers run only on request."
                     : "Choose whether to start local servers on the welcome screen before changing this setting.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Stepper("Request timeout of \(Int(prefs.mcpBenchTimeoutSeconds)) seconds",
                        value: $prefs.mcpBenchTimeoutSeconds, in: 5...120, step: 5)
                Button("Review MCP servers") {
                    model.navigate(to: .inventory(.mcp))
                    openWindow(id: HerdwayWindow.main)
                }
            } header: {
                SuiteBadge(project: .mcpTare, suffix: "Server checks")
            }
            Section("What a check runs") {
                Text("MCPTare starts a local server with your login environment, measures the size of its tool definitions, then stops it. Claude Code project settings apply only in trusted folders.")
                Text("Local servers can use credentials or the network. Launchers such as npx -y and uvx may download packages.")
                Text("For each remote project check, review the destination, headers and variable names before allowing the connection.")
            }
            .font(.callout)
            Section("Privacy") {
                Text("Herdway sends no session data with server checks. MCPTare contacts HTTP servers only on request. Herdway checks for updates when you ask or opt into weekly checks.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct SuiteSettingsTab: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            SuiteDirectory { openWindow(id: HerdwayWindow.main) }
        }
        .background(HerdwayTheme.canvas)
    }
}

enum SettingsCopy {
    static var notices: String {
        HerdwayL10n.string("Alerts appear at 80% used or on a provider warning, and again at 95%. Each alert appears once per period and requires a reading from the last 30 minutes. For low quotas, Herdway schedules a reminder for the recorded reset time. It does not contact the provider to confirm the reset.")
    }

    static var liveNotices: String {
        HerdwayL10n.format("Herdway alerts you once if Claude Code waits %lld seconds for an answer, or %lld seconds when the terminal is in front. A dialog over running work must stay open for %lld seconds. Codex records turn endings but omits approval prompts. A turn alert reports completion or a recorded error. Stopped turns and turns that end with the terminal in front are skipped. Click an alert to bring the session’s app forward.", Int(LiveNotifier.waitGrace), Int(LiveNotifier.waitGraceInFront), Int(LiveNotifier.dialogGrace))
    }

    /// The lengths the picker offers, with a stored value outside them kept as its own row rather than
    /// silently replaced by the nearest one.
    nonisolated static func turnChoices(including current: Int) -> [Int] {
        (LiveNotifier.turnChoices + [current]).reduce(into: [Int]()) { if !$0.contains($1) { $0.append($1) } }.sorted()
    }
}

/// What the last refresh cost, and what it could not read.
///
/// This tab exists because Herdway's own window did not come up: four launches in a row sat for over two
/// minutes inside one `open()` on one project's instruction file, and there was nowhere in the app that would
/// have said so. Every read now has a deadline, and the ones that cost anything are listed here.
struct DiagnosticsTab: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let io = model.scanIO
        Form {
            Section {
                HStack(alignment: .firstTextBaseline) {
                    Text("Review a text report with scan results, versions and recent Herdway crashes.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("View report…") { openWindow(id: HerdwayWindow.diagnosticReport) }
                }
            }
            Section("Folder access") {
                ForEach(ProtectedFolder.allCases) { f in
                    LabeledContent(f.displayName) {
                        Text((model.folderAccess[f] ?? .notProbed).label).font(.callout).foregroundStyle(stateColor(model.folderAccess[f] ?? .notProbed))
                    }
                }
                Text("Herdway asks for access only to folders it needs. It skips a folder while macOS is waiting for your answer.")
                    .font(.caption).foregroundStyle(.secondary)
                // A refusal is not asked about twice, so without a way to the pane that undoes it, "Don't Allow"
                // pressed once by mistake would read as a folder Herdway can never see.
                if model.folderAccess.values.contains(where: \.isDenied) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("To restore access, allow Herdway in Files & Folders, then quit and reopen Herdway.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Open Files & Folders…") { NSWorkspace.shared.open(ProtectedFolder.privacySettingsURL) }
                    }
                }
                LabeledContent("Signed") {
                    Text(model.codeSignature?.label ?? HerdwayL10n.string("Checking…")).font(.callout)
                        .foregroundStyle(model.codeSignature?.survivesRebuild == false ? Color.caution : Color.secondary)
                }
                // Why the same dialog keeps coming back is a property of how this copy was signed, not of
                // anything the app does at runtime. It costs one sentence to say so, and leaving it out is
                // what makes a person answer the question a fourth time wondering what they did wrong.
                if let signature = model.codeSignature {
                    Text(signature.folderConsentNote)
                        .font(.caption).foregroundStyle(signature.survivesRebuild ? Color.secondary : Color.caution)
                }
            }
            Section("Last refresh") {
                ForEach(ScanPhase.allCases) { p in
                    if let e = model.phases[p] {
                        LabeledContent(p.label) {
                            HStack(spacing: 6) {
                                Text(e.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                Text(phaseValue(e)).font(.herdwayMono.monospacedDigit())
                            }
                        }
                    }
                }
            }
            Section("File reads") {
                LabeledContent("Guarded reads") { Text("\(io.operations.formatted()) in \(Format.duration(io.totalSeconds))").font(.herdwayMono.monospacedDigit()) }
                LabeledContent("Deadline per read") { Text(Format.duration(io.deadline)).font(.herdwayMono.monospacedDigit()) }
                if io.timeouts > 0 {
                    LabeledContent("Timed out") { Text("\(io.timeouts)").font(.herdwayMono.monospacedDigit()).foregroundStyle(.caution) }
                }
                if io.slowest.isEmpty {
                    Text("No read took \(Format.duration(0.25)) or longer, and none was refused.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(io.slowest.prefix(12)) { a in
                        HStack {
                            Text(FS.abbreviate(a.path)).font(.herdwayMono).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(Format.duration(a.seconds)).font(.herdwayMono.monospacedDigit())
                                .foregroundStyle(a.outcome.isNoteworthy ? Color.caution : Color.secondary)
                        }
                        .help(a.outcome.explanation ?? "read in \(Format.duration(a.seconds))")
                    }
                }
                Text("This list shows the slowest reads from the last refresh. If a file takes too long, Herdway records the timeout and continues scanning.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func phaseValue(_ e: PhaseProgress) -> String {
        switch e.state {
        case .pending: "—"
        case .running: HerdwayL10n.string("running")
        case .done(let s): Format.duration(s)
        case .skipped: HerdwayL10n.string("skipped")
        }
    }

    private func stateColor(_ s: FolderAccessState) -> Color {
        switch s {
        case .granted: .secondary
        case .waiting: .caution
        case .denied: .critical
        case .notProbed, .absent, .notNeeded: .secondary
        }
    }
}
