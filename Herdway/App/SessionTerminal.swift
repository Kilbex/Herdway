import AppKit

enum ResumeDirectorySource: String, Codable, Sendable {
    case recorded, inferred
}

/// Only generated commands are executable. A legacy cache's free-form command remains copyable.
enum SessionTerminal {
    static func command(for session: SessionRecord) -> String? {
        guard SessionResume.isAvailable(session), !session.isChild,
              !session.sessionId.isEmpty, !session.sessionId.hasPrefix("-"),
              !session.sessionId.contains("\0") else { return nil }
        let id = Shell.quote(session.sessionId)
        let command: String
        switch session.agent {
        case .claude: command = "claude --resume \(id)"
        case .codex: command = "codex resume \(id)"
        case .opencode: command = "opencode --session \(id)"
        case .copilot: command = "copilot --resume \(id)"
        case .antigravity: command = "agy --conversation=\(id)"
        case .cursor: return nil
        }
        return session.resumeCommand == command ? command : nil
    }

    static func recordedFolderProblem(_ session: SessionRecord) -> String? {
        if session.resumeDirectorySource == .inferred {
            return "This folder was guessed from the transcript's storage name: \(session.projectPath). Copy the command and check the folder first."
        }
        guard session.resumeDirectorySource == .recorded,
              session.projectPath.hasPrefix("/"), !session.projectPath.contains("\0") else {
            return "The session has no verified recorded folder. Copy the command and choose its folder in Terminal."
        }
        return nil
    }

    static func sourceProblem(_ session: SessionRecord) -> String? {
        if let reason = recordedFolderProblem(session) { return reason }
        guard command(for: session) != nil else {
            return "This session has no supported Terminal launch command. You can inspect and copy its recorded command."
        }
        return nil
    }

    /// Called off the main actor, both when presenting the action and immediately before preparing a script.
    static func problem(_ session: SessionRecord) -> String? {
        sourceProblem(session) ?? directoryProblem(session.projectPath)
    }

    static func directoryProblem(_ path: String) -> String? {
        let directory = GuardedIO.isDirectory(path)
        guard let exists = directory.exists else {
            return "The recorded folder could not be checked: \(path). Copy the command and check the folder in Terminal."
        }
        guard exists else {
            return "The folder this session ran in is gone or unavailable: \(path). Copy the command and choose a folder in Terminal."
        }
        return nil
    }

    static func script(projectPath: String, command: String) -> String {
        """
        #!/bin/sh
        /bin/rm -f -- "$0"
        \(SessionResume.line(projectPath: projectPath, command: command))
        herdway_resume_status=$?
        if [ "$herdway_resume_status" -ne 0 ]; then
            printf '\\nThe resume command exited with status %s. You can try again here.\\n' "$herdway_resume_status"
        fi
        exec "${SHELL:-/bin/zsh}" -l

        """
    }

    static func prepare(_ session: SessionRecord, directory: URL) throws -> URL {
        if let reason = problem(session) { throw LaunchProblem(reason: reason) }
        guard let command = command(for: session) else { throw LaunchProblem(reason: "No supported resume command.") }
        return try prepare(projectPath: session.projectPath, command: command, directory: directory)
    }

    /// Both resume and continue use the same private, one-use script writer.
    static func prepare(projectPath: String, command: String, directory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values.isSymbolicLink != true, values.isDirectory == true else {
            throw LaunchProblem(reason: "The resume cache is not a private directory.")
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        // A script that Terminal never opened must not accumulate indefinitely.
        for old in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        where old.pathExtension == "command" && old.lastPathComponent.hasPrefix("resume-") {
            if let date = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date < Date().addingTimeInterval(-86_400) { try? fm.removeItem(at: old) }
        }
        let url = directory.appending(path: "resume-\(UUID().uuidString).command")
        try Data(script(projectPath: projectPath, command: command).utf8).write(to: url, options: .withoutOverwriting)
        do { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
        catch { try? fm.removeItem(at: url); throw error }
        return url
    }

    struct LaunchProblem: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}

@MainActor protocol SessionTerminalBridge {
    func open(_ script: URL) async throws
}

struct SystemSessionTerminal: SessionTerminalBridge {
    func open(_ script: URL) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw SessionTerminal.LaunchProblem(reason: "Terminal could not be found. Copy the resume command instead.")
        }
        _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init())
    }
}

extension AppModel {
    func liveSession(for session: SessionRecord) -> LiveSession? {
        runtime.liveSessions.first { $0.isProcessAlive && $0.agent == session.agent && $0.sessionId == session.sessionId }
    }

    func resumeActionTitle(for session: SessionRecord) -> String {
        guard let live = liveSession(for: session) else { return SessionResume.title }
        return live.hostApp.map(LiveStateCopy.jumpTitle) ?? "Show in Live Runtime"
    }

    @discardableResult
    func resumeSession(_ session: SessionRecord) async -> Bool {
        if let live = liveSession(for: session) {
            if jump(to: live), let host = live.hostApp { resumeNotice("Opened \(host.name)") }
            else { navigate(to: .runtime); resumeNotice("Opened Live Runtime") }
            return true
        }
        guard !resumingSessionIDs.contains(session.id) else { return false }
        resumingSessionIDs.insert(session.id)
        defer { resumingSessionIDs.remove(session.id) }
        do {
            let script = try await Task.detached(priority: .userInitiated) {
                try SessionTerminal.prepare(session, directory: FS.cachesDirectory.appending(path: "Resume"))
            }.value
            // The runtime sampler can discover a live process while the folder is being checked.
            if Task.isCancelled || liveSession(for: session) != nil {
                try? FileManager.default.removeItem(at: script)
                if let live = liveSession(for: session) {
                    if !jump(to: live) { navigate(to: .runtime) }
                    resumeNotice("This session is already running. Opened its live session.")
                }
                return false
            }
            do { try await sessionTerminal.open(script) }
            catch { try? FileManager.default.removeItem(at: script); throw error }
            resumeNotice("Opened in Terminal")
            return true
        } catch {
            await resumeLocations.check(session, force: true)
            resumeNotice(error.localizedDescription + " Copy resume command remains available.")
            return false
        }
    }

    private func resumeNotice(_ text: String) {
        noticeRecordID = nil
        actionNotice = text
        HerdwayAccessibility.announce(text)
    }
}
