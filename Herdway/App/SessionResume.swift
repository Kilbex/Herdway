import Foundation

/// The Overview's short return path. Only dated, nonempty conversations belong here; child runs stay with
/// their parent. Keep a bounded list in one pass so a live refresh does not sort the entire session history.
enum RecentSessions {
    static func activityDate(_ session: SessionRecord) -> Date? {
        [session.startedAt, session.endedAt].compactMap { $0 }.max()
    }

    static func select(from records: [SessionRecord], limit: Int = 3, excluding live: Set<String> = []) -> [SessionRecord] {
        guard limit > 0 else { return [] }
        var recent: [SessionRecord] = []
        for session in records where !session.isChild && !session.isEmptyRun {
            guard let date = activityDate(session) else { continue }
            let position = recent.firstIndex {
                let other = activityDate($0) ?? .distantPast
                return date > other || (date == other && session.id < $0.id)
            } ?? recent.endIndex
            guard position < limit, live.isEmpty || !live.contains(session.id) else { continue }
            recent.insert(session, at: position)
            if recent.count > limit { recent.removeLast() }
        }
        return recent
    }

    static func title(_ session: SessionRecord) -> String {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty && title != "(untitled)" { return title }
        let prompt = session.firstPrompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return prompt.isEmpty ? "Untitled conversation" : String(prompt.prefix(160))
    }
}

/// The copy fallback shared by every resume surface. SessionTerminal owns validated executable handoffs.
///
/// The command is the one each session reader records on the session (`SessionRecord.resumeCommand`). Each was
/// checked on 2026-10-02 against the CLI installed on this Mac:
/// - Claude Code 2.1.287, the binary's strings: `-r, --resume [value]`, "Resume a conversation by session ID, or open
///   interactive picker with optional search term". A session is found under its project's folder, hence the `cd`.
/// - Codex 0.159.2, the binary's strings: the `resume` subcommand, "Resume a previous interactive session (picker by
///   default; use --last to continue the most recent)", and the TUI's own hint `codex resume <id>`.
/// - OpenCode 1.14.29, the binary: the TUI command (`$0 [project]`) takes `--session`/`-s`, "session id to continue".
/// - Copilot CLI 1.0.39, `app.js`: `--resume [value]`, "Resume from a previous session (optionally specify session ID,
///   task ID, or name…)". It prints `copilot --resume=<id>` itself; commander reads `--resume <id>` the same way.
/// - Antigravity `agy` 1.2.14, the binary: `--conversation`, which it prints itself as the way back
///   (`agy --conversation=%s`). Only `agy`'s own conversations: the app and the IDE open theirs from their windows.
/// A spawned run has no command of its own — it is resumed with the session that spawned it — so it is not offered
/// Resume, and nor is an app or IDE conversation.
enum SessionResume {
    /// A line that changes to the session's folder and resumes it.
    ///
    /// The folder goes through `Shell.quote`. Inside double quotes `$( )`, backticks and `\` still run, so a folder
    /// called `proj$(touch x)` ran its command when the line was pasted, and `my$dir` changed to the wrong place. A
    /// session with no recorded folder gets no `cd` at all: `cd ""` fails in bash and does nothing in zsh.
    static func line(projectPath: String, command: String) -> String {
        projectPath.isEmpty ? command : "cd \(Shell.quote(projectPath)) && \(command)"
    }

    /// The line for `session`, or nil when its agent recorded no way to resume it.
    static func line(for session: SessionRecord) -> String? {
        guard let command = session.resumeCommand?.trimmingCharacters(in: .whitespaces), !command.isEmpty else { return nil }
        return line(projectPath: session.projectPath, command: command)
    }

    /// Whether `session` gets a Resume button at all.
    static func isAvailable(_ session: SessionRecord) -> Bool { line(for: session) != nil }

    static let title = "Resume in Terminal"
    static let copyTitle = "Copy resume command"
    static let menuSubtitle = "Opens the recorded session in Terminal"
    static let copiedNotice = "Copied — paste in Terminal"
    static let copiedAnnouncement = "Resume command copied. Paste it in Terminal."

    static func help(_ session: SessionRecord) -> String {
        "Copy a line that opens this session again in \(session.agent.displayName), then paste it in Terminal"
    }
}

extension AppModel {
    /// Puts `session`'s resume line on the pasteboard and says so at the foot of the window.
    ///
    /// Through `finder`, the seam Copy Path already uses, so a test records the line instead of replacing what the
    /// person running the suite last copied. Not a change Herdway wrote a backup for, so the notice carries no Undo.
    @discardableResult
    func copyResumeLine(for session: SessionRecord) -> Bool {
        guard let line = SessionResume.line(for: session) else { return false }
        finder.copy(line)
        noticeRecordID = nil
        actionNotice = SessionResume.copiedNotice
        HerdwayAccessibility.announce(SessionResume.copiedAnnouncement)
        return true
    }
}
