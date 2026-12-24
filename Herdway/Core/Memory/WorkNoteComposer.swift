import Foundation
import MemoPierKit
import MemoPierWire

extension SessionRecord.CommandExecutions {
    var workNoteValue: MemoryJSON {
        .object(["run": .number(Double(run)), "failed": .number(Double(failed))])
    }
}

/// Quotations and recorded counts only. This value goes directly to worknote.put;
/// it is never part of SessionRecord, labels, a log, or a pilot report.
enum WorkNoteComposer {
    static func changedFiles(_ files: [ChangedFile], root: String) -> [ChangedFile] {
        let canonicalRoot = Wire.canonical(root)
        return files.filter {
            guard $0.tally.wasChanged && $0.path.hasPrefix("/") else { return false }
            let canonicalPath = Wire.canonical($0.path)
            return canonicalPath != canonicalRoot && Wire.under(canonicalPath, canonicalRoot)
        }
    }
    private static func commands(_ session: SessionRecord) -> MemoryJSON? {
        guard session.transcriptFullyParsed != false else { return nil }
        if let counts = session.commandExecutions { return counts.workNoteValue }
        let names: Set<String> = ["Bash", "exec_command", "shell", "shell_command", "local_shell"]
        func total(_ calls: [String: Int]) -> Int {
            calls.filter { names.contains($0.key.components(separatedBy: ".").last ?? $0.key) }.values.reduce(0, +)
        }
        let run = total(session.toolCalls)
        guard run > 0 else { return nil }
        var result: [String: MemoryJSON] = ["run": .number(Double(run))]
        // Older Codex calls have no shell failure flag. Claude records errors on the tool result.
        if session.agent == .claude { result["failed"] = .number(Double(total(session.toolErrors))) }
        return .object(result)
    }
    private static func gitWord(_ state: GitFileState) -> String {
        switch state {
        case .committedSince: "committed since"
        case .modified(let deleted): deleted ? "deleted" : "modified"
        case .untracked: "untracked"
        case .ignored: "ignored"
        case .cleanNoCommitSince: "clean"
        default: "unknown"
        }
    }
    static func make(_ input: HandoffInputs, root: String, state: String, filedAs: String, catchUp: Bool = false) -> MemoryJSON {
        let session = input.session
        var source: [String: MemoryJSON] = ["agent": .string(session.agent.memoryActor), "id": .string(session.sessionId)]
        if let version = session.cliVersion { source["agent_version"] = .string(version) }
        if let surface = session.hostSurface {
            source["surface"] = .string(surface == .antigravityIDE ? "ide" : [.codexDesktop, .claudeDesktop, .antigravityApp].contains(surface) ? "desktop" : surface.ordinary ? "terminal" : "unknown")
        }
        var result: [String: MemoryJSON] = ["session": .object(source), "folder": .string(session.projectPath),
            "filed_as": .string(filedAs), "state": .string(state), "observed": .number(input.now.timeIntervalSince1970),
            "writer": .string("Herdway"), "transcript": .string(session.transcriptPath)]
        if catchUp { result["catch_up"] = .bool(true) }
        if let start = session.startedAt { result["started"] = .number(start.timeIntervalSince1970) }
        // `recap` (`away_summary`) is written minutes after a turn ends while idle and does not
        // advance `session.endedAt`; keep its timestamp in `recap.at` so `last_record` stays
        // aligned with the session's turn clock for subsequent state/file/command updates.
        if let last = [session.endedAt, input.last.prompt?.at, input.last.reply?.at].compactMap({ $0 }).max() {
            result["last_record"] = .number(last.timeIntervalSince1970)
        }
        if let branch = session.gitBranch { result["branch"] = .string(branch) }
        var ending: [String: MemoryJSON] = ["kind": .string(session.lastTurnEnding?.kind.rawValue ?? "none")]
        if let words = input.endingWords { ending["words"] = .string(words) }
        result["ending"] = .object(ending)
        var redactions = 0
        func quote(_ raw: String, at: Date?, limit: Int, more: Int = 0) -> MemoryJSON {
            let screened = TextSafety.redactQuoted(raw, truncated: more > 0)
            redactions += screened.replacements
            let text = screened.text
            var value: [String: MemoryJSON] = ["text": .string(String(text.prefix(limit))), "more": .number(Double(more + max(0, text.count - limit)))]
            if let at { value["at"] = .number(at.timeIntervalSince1970) }
            return .object(value)
        }
        func promptText(_ text: String) -> String {
            text.replacingOccurrences(of: #"</?pasted_content(?:\s+[^>]*)?>"#, with: "", options: .regularExpression)
        }
        let first = session.firstPrompt
        if session.userMessages == 1, let prompt = input.last.prompt {
            result["first_prompt"] = quote(promptText(prompt.text), at: prompt.at ?? session.startedAt, limit: 600)
        } else {
            if !first.isEmpty, session.firstPromptCharacters != nil {
                result["first_prompt"] = quote(promptText(first), at: session.startedAt, limit: 600, more: max(0, (session.firstPromptCharacters ?? first.count) - first.count))
            }
            if let last = input.last.prompt { result["last_prompt"] = quote(promptText(last.text), at: last.at, limit: 600) }
        }
        if let reply = input.last.reply { result["last_reply"] = quote(reply.text, at: reply.at, limit: 12000) }
        if let recap = input.last.recap { result["recap"] = quote(recap.text, at: recap.at, limit: 600) }
        result.merge(fileFields(input, root: root)) { _, new in new }
        result["commands"] = commands(session)
        if let resume = SessionResume.line(for: session) { result["resume"] = .string(resume) }
        result["writer_redactions"] = .number(Double(redactions))
        return .object(result)
    }
    static func fileFields(_ input: HandoffInputs, root: String) -> [String: MemoryJSON] {
        var result: [String: MemoryJSON] = [:]
        if input.session.fileEditsUnread == true {
            result["files"] = .array([])
            result["files_total"] = .number(0)
            result["files_incomplete"] = .bool(true)
        } else if let files = input.files {
            let changed = changedFiles(files, root: root)
            let rows = changed.prefix(30).map { file -> MemoryJSON in
                let path = String(Wire.canonical(file.path).dropFirst(Wire.canonical(root).count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                var value: [String: MemoryJSON] = ["path": .string(path)]
                let git = input.git.state(of: file.path, tally: file.tally)
                if git.state.wasAnswered { value["git"] = .string(gitWord(git.state)) }
                return .object(value)
            }
            result["files"] = .array(rows)
            result["files_total"] = .number(Double(changed.count))
            result["files_incomplete"] = .bool(input.fileCoverage?.isIncomplete ?? false)
            if let at = input.git.checkedAt { result["git_read_at"] = .number(at.timeIntervalSince1970) }
        }
        return result
    }
}
