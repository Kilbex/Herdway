import SwiftUI

/// The first launch: what Herdway reads, what it changes, and the one thing it asks permission for.
///
/// Up before the launch scan asks macOS for Desktop, Documents or Downloads (`AppModel.awaitWelcome`), so a
/// person reads why those dialogs are coming before they come. Every sentence here is about this Mac: the agents
/// whose folders exist and the folders the scan is about to ask for, both found before anything was scanned.
struct WelcomeSheet: View {
    @EnvironmentObject private var model: AppModel
    @State private var autoBench = true
    @State private var showingDetails = false
    @State private var showingWhy = false
    /// Where this copy runs from. `.current` in the app; a test passes the case it lays out.
    private let location: InstallLocation

    init(location: InstallLocation = .current) { self.location = location }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HerdwayRangeHeader(title: "Welcome to Herdway", subtitle: WelcomeCopy.tagline)
                    VStack(alignment: .leading, spacing: 18) {
                        if let warning = WelcomeCopy.location(location) {
                            Label(warning, systemImage: "externaldrive.badge.exclamationmark")
                                .font(.callout)
                                .foregroundStyle(.caution)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.caution.opacity(0.09), in: RoundedRectangle(cornerRadius: Metrics.tileRadius))
                        }
                        row("folder", WelcomeCopy.reads, detail: WelcomeCopy.found(model.welcomeAgents))
                        row("arrow.uturn.backward", WelcomeCopy.changesShort)
                        row("bell", WelcomeCopy.noticesShort)
                        details
                    }
                    .padding(.horizontal, 28).padding(.vertical, 22)
                }
            }
            // Measure the content before the first draw. Long disclosures can scroll while the choice stays visible.
            .frame(maxHeight: 510)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            consent
        }
        .frame(width: 560)
        .background(HerdwayTheme.canvas)
        // The first scan needs an explicit answer. Escape cannot silently authorize it.
        .interactiveDismissDisabled()
        .onAppear { autoBench = model.preferences.autoBenchStdio }
    }

    private var details: some View {
        DisclosureGroup(isExpanded: $showingDetails) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(WelcomeCopy.details(agents: model.welcomeAgents, folders: model.welcomeFolders), id: \.self) {
                    Text($0)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 10)
            .textSelection(.enabled)
        } label: {
            Text(WelcomeCopy.moreLabel)
                .font(.callout.weight(.medium))
                .foregroundStyle(HerdwayTheme.accentText)
        }
        .accessibilityHint("Shows what Herdway reads, changes and runs")
    }

    private var consent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle(WelcomeCopy.benchShort, isOn: $autoBench)
                        .toggleStyle(.checkbox)
                        .accessibilityHint(WelcomeCopy.serverWarning)
                    Button("Why?") { showingWhy = true }
                        .buttonStyle(.inlineLink)
                        .accessibilityLabel("Why start local MCP servers?")
                        .popover(isPresented: $showingWhy) {
                            Text(WelcomeCopy.bench)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(16).frame(width: 352)
                        }
                }
                Text(WelcomeCopy.serverWarning)
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.leading, 21)
            }
            HStack(spacing: 10) {
                Text(WelcomeCopy.next(model.welcomeFolders))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !model.preferences.firstLaunchDone {
                    Button("Quit") { model.quit() }
                }
                Button(model.preferences.firstLaunchDone ? "Done" : "Scan my Mac") {
                    model.finishWelcome(autoBench: autoBench)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 28).padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HerdwayTheme.surface)
    }

    private func row(_ symbol: String, _ text: String, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(HerdwayTheme.accentText)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.body.weight(.medium))
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The welcome's sentences, as functions of what was found, so a test can read them without a window.
enum WelcomeCopy {
    static func agents(_ agents: [AgentKind]) -> String {
        guard !agents.isEmpty else {
            return HerdwayL10n.string("The folders your coding agents keep, such as ~/.claude and ~/.codex. Once you run an agent, Herdway can show its sessions and settings.")
        }
        return HerdwayL10n.format("The folders your coding agents keep, and the projects they have opened. Found on this Mac: %@.", Format.list(agents.map(\.displayName)))
    }

    static func folders(_ folders: Set<ProtectedFolder>) -> String {
        guard !folders.isEmpty else {
            return HerdwayL10n.string("None of your agents' projects is in Desktop, Documents or Downloads, so macOS has nothing to ask you about.")
        }
        let names = ProtectedFolder.allCases.filter(folders.contains).map(\.displayName)
        // "May": macOS asks only about a folder it has no answer for, and a copy signed like one answered before —
        // or a Mac that answered and is being shown this again from the Help menu — is not asked at all. Nothing
        // Herdway can call finds out which without raising the dialog itself.
        if names.count == 1 {
            return HerdwayL10n.format("Your agents have projects in %@. macOS guards that folder, so it may ask you once. Herdway reads agent instructions, skills and settings there.", names[0])
        }
        return HerdwayL10n.format("Your agents have projects in %@. macOS guards those folders, so it may ask you once about each. Herdway reads agent instructions, skills and settings there.", Format.list(names))
    }

    /// Said when this copy will not be there next time: opened from the disk image, or from where it was
    /// downloaded, which macOS runs from a temporary folder (App Translocation). Nil for a copy in Applications.
    static func location(_ location: InstallLocation) -> String? {
        switch location {
        case .diskImage:
            HerdwayL10n.string("Herdway is running from the disk image. Quit it, drag Herdway to Applications and open it from there. This copy goes away when the image is ejected.")
        // Opened straight from the disk image, an unnotarized copy is translocated too, so this is the case a DMG
        // user meets most; the sentence names both ways in rather than guessing which one it was.
        case .translocated:
            HerdwayL10n.string("macOS is running a temporary copy of Herdway because it was opened from the disk image or the folder it was downloaded to. Quit it, drag Herdway to Applications and open it from there.")
        case .applications, .elsewhere:
            nil
        }
    }

    static var changes: String { HerdwayL10n.string("Herdway does not edit your agent files until you choose a fix. Every edit shows the exact lines first, creates a backup, and can be undone.") }

    static var network: String { HerdwayL10n.string("Herdway has no account or telemetry. Its scan reads local records. MCP servers may contact their services. Checking Antigravity quota uses agy to contact its provider, including during automatic refreshes.") }

    /// The one thing Herdway does on its own after the welcome that a person would notice: a notification. Named
    /// here so the macOS permission dialog, when it comes, is a question they have already read about.
    ///
    /// Two kinds since T82: a quota window, and a live session that has stopped for its person or finished a long
    /// turn. Both are named, because the permission question arrives with whichever is due first.
    static var notices: String { HerdwayL10n.string("When a quota window runs low, Herdway says so with a notification, and again when that window resets — from the reading your agent cached, never from the vendor. It also says when an agent has been waiting for you, or has finished a long turn — from the agent's own record of the session. macOS asks you the first time a notification is due. You can turn each kind off in Settings ▸ General ▸ Notifications.") }

    // MARK: What the welcome shows before anything is expanded

    static var tagline: String { HerdwayL10n.string("Find sessions across coding agents.") }
    static var reads: String { HerdwayL10n.string("Herdway reads local agent records.") }
    static var changesShort: String { HerdwayL10n.string("Preview fixes first. You can undo every change to a file.") }
    static var noticesShort: String { HerdwayL10n.string("Get alerts for low quotas and waiting agents.") }
    static var benchShort: String { HerdwayL10n.string("Briefly start eligible local MCP servers after scans") }
    static var serverWarning: String { HerdwayL10n.string("Servers may download packages or use credentials.") }
    static var moreLabel: String { HerdwayL10n.string("Scan details and privacy") }

    /// "Found: Claude Code and Codex", or what happens when nothing is found yet.
    static func found(_ agents: [AgentKind]) -> String {
        agents.isEmpty ? HerdwayL10n.string("No agent yet — Herdway fills in once one has run") : HerdwayL10n.format("Found: %@", Format.list(agents.map(\.displayName)))
    }

    /// Name the folders macOS may ask about before the first scan.
    static func next(_ folders: Set<ProtectedFolder>) -> String {
        guard !folders.isEmpty else { return HerdwayL10n.string("Herdway indexes session history on this Mac.") }
        return HerdwayL10n.format("macOS may ask about %@ next.", Format.list(ProtectedFolder.allCases.filter(folders.contains).map(\.displayName)))
    }

    /// Everything shown before the disclosure is opened, in order — what the word budget is measured on.
    static func visible(agents: [AgentKind], folders: Set<ProtectedFolder>) -> [String] {
        [HerdwayL10n.string("Welcome to Herdway"), tagline, reads, found(agents), changesShort, noticesShort, moreLabel, benchShort, HerdwayL10n.string("Why?"), serverWarning,
         next(folders), HerdwayL10n.string("Quit"), HerdwayL10n.string("Scan my Mac")]
    }

    /// Keep all consent details available before the scan starts.
    static func details(agents: [AgentKind], folders: Set<ProtectedFolder>) -> [String] {
        [Self.agents(agents), Self.folders(folders), changes, network, git, notices, bench]
    }

    /// The one thing a scan runs in a project's own folder (HANDOFF_PLAN T99), said before the first scan runs it.
    static var git: String { HerdwayL10n.string("After a scan, Herdway asks git — status, ls-files and log, read-only — about the files your agents changed, in the checkouts they worked in. It never writes to git. You can turn off these checks in Settings ▸ General ▸ Scans.") }

    static var bench: String { HerdwayL10n.string("With automatic checks on, Herdway starts eligible local servers after a scan, asks for their tools and stops them. This includes personal servers and enabled servers in folders trusted by Claude Code or Codex. A server may download its package (npx -y, uvx) or need credentials. Remote servers run only on request. Other project connections need your approval for each check. You can change automatic checks in Settings ▸ MCPTare.") }
}
