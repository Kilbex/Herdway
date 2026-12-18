import Foundation

// MARK: - What it asked: permission decisions as Claude Code records them (RECORD_PLAN T90)
//
// From build 2.1.294 Claude Code writes, beside every tool result, who allowed or refused the call:
// `permissionDecision {decision, source, reasonType}` on the user record that carries `toolUseResult`. 4,048 of the 4,055
// results 2.1.294 wrote on this Mac carry it, and none of the 55,704 that 2.1.257–2.1.287 wrote do (L23). It is the
// first record of the prompts a person answers — the pain that runs through every column of the plan's field survey —
// and nothing in Herdway counted one.
//
// Kept as the agent wrote it: each (decision, source, reasonType) triple and how often it occurred, so a value this
// build has never seen is counted under its own words rather than folded into a neighbour. The groupings below are
// views of those counts, named the way the inspector speaks.

/// Who decided one tool call, in Claude Code's own words.
struct PermissionSource: Codable, Hashable, Sendable {
    /// `accept` or `reject`.
    var decision: String
    /// `config`, `hook`, `classifier`, `user_permanent`, `user_temporary`, `user_abort`, `user_reject`, `unknown`.
    var source: String
    /// `rule`, `mode`, `classifier`, `hook`, `safetyCheck`, `other`… Absent when a person answered: the binary drops it
    /// for an `ask` outcome and for every `user_*` source.
    var reasonType: String?

    init(decision: String, source: String, reasonType: String? = nil) {
        self.decision = decision; self.source = source; self.reasonType = reasonType?.nonEmpty
    }

    /// From the record's `permissionDecision` object, or nil when it has none Herdway can read.
    init?(_ object: [String: Any]?) {
        guard let object, let decision = object.string("decision")?.nonEmpty, let source = object.string("source")?.nonEmpty else { return nil }
        self.init(decision: decision, source: source, reasonType: object.string("reasonType"))
    }

    var key: String { [decision, source, reasonType ?? ""].joined(separator: "|") }
    init?(key: String) {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return nil }
        self.init(decision: parts[0], source: parts[1], reasonType: parts[2])
    }

    var accepted: Bool { decision == "accept" }
    /// A person answered a prompt: allow once, always allow, deny, or Escape at the prompt.
    var byPerson: Bool { source.hasPrefix("user_") }
    /// Auto mode's classifier decided — written `config` + `classifier` by 2.1.294, or `classifier` alone.
    var byAutoMode: Bool { source == "classifier" || reasonType == "classifier" }

    /// "allowed by you (allow once)", "allowed by your rules", "allowed by auto mode", "refused by auto mode"… The
    /// words the inspector's command rows and the prompts block use.
    var phrase: String {
        let verb = accepted ? "allowed" : "refused"
        switch source {
        case "user_temporary": return "allowed by you (allow once)"
        case "user_permanent": return "allowed by you (always allow)"
        case "user_reject": return "denied by you"
        case "user_abort": return "stopped by you at the prompt"
        case "declined": return "declined, as Codex recorded it"
        case "hook": return "\(verb) by a hook"
        case "classifier": return "\(verb) by auto mode"
        default:
            switch reasonType {
            case "rule": return "\(verb) by your rules"
            case "mode": return "\(verb) by the permission mode"
            case "classifier": return "\(verb) by auto mode"
            case "hook": return "\(verb) by a hook"
            case .some(let r): return "\(verb) (\(source), \(r))"
            case nil: return "\(verb) (\(source))"
            }
        }
    }
}

/// One session's permission decisions, counted.
struct PermissionTally: Codable, Hashable, Sendable {
    /// `PermissionSource.key` → tool calls it decided.
    var decisions: [String: Int] = [:]
    /// Tool results that carry Claude Code's own denial sentence, whoever denied.
    var denialResults = 0
    /// Refused tool calls by Claude Code's own `toolDenialKind` — `user-rejected` (No or Escape at the prompt),
    /// `permission-rule`, `automode-blocked`… It is written from 2.1.257 on, before `permissionDecision` existed, so it is
    /// the one account of a person's own refusals an older build gives: 91 `user-rejected` here, 85 of them by 2.1.280.
    var denialKinds: [String: Int] = [:]

    /// Calls a person refused at the prompt, by the agent's own word for it.
    var deniedAtPrompt: Int { denialKinds["user-rejected"] ?? 0 }
    /// Bash commands a person allowed at a prompt, by the prefix rule Claude Code itself would write for them
    /// (`PromptPrefix`), and the prefixes anyone refused. At most `prefixLimit` of each: these are rule names, the one
    /// piece of a command line the index keeps, because T93's finding is a question about every session at once.
    var approvedPrefixes: [String: Int] = [:]
    var refusedPrefixes: [String: Int] = [:]

    static let prefixLimit = 20

    mutating func noteApproved(_ prefix: String) {
        guard approvedPrefixes[prefix] != nil || approvedPrefixes.count < Self.prefixLimit else { return }
        approvedPrefixes[prefix, default: 0] += 1
    }
    mutating func noteRefused(_ prefix: String) {
        guard refusedPrefixes[prefix] != nil || refusedPrefixes.count < Self.prefixLimit else { return }
        refusedPrefixes[prefix, default: 0] += 1
    }

    /// Whether a tool result's text is Claude Code's own denial.
    static func isDenial(_ text: String) -> Bool {
        let head = text.prefix(400)
        return denialPhrases.contains { head.localizedCaseInsensitiveContains($0) }
    }
    /// Claude Code 2.1.294's own denial sentences: the main session's, a sub-agent's, and the executor's.
    static let denialPhrases = ["doesn't want to proceed with this tool use", "Permission for this tool use was denied",
                                "User rejected tool use"]

    var total: Int { decisions.values.reduce(0, +) }
    func count(where match: (PermissionSource) -> Bool) -> Int {
        decisions.reduce(0) { sum, entry in PermissionSource(key: entry.key).map { match($0) ? sum + entry.value : sum } ?? sum }
    }

    /// Prompts a person answered, by how.
    var allowOnce: Int { count { $0.source == "user_temporary" } }
    /// The prompts where a person chose "always allow". In an interactive session a later call the rule it saved allows
    /// is recorded as `config` + `rule` and counts under `byRules`; in an SDK session one from local or user settings is
    /// `user_permanent` again, which is what the binary's note — "both the click and later cache hits" — describes
    /// (2.1.294 `V0o` @194355462, `R3o` @193981970).
    var allowAlways: Int { count { $0.source == "user_permanent" } }
    var deniedByYou: Int { count { $0.source == "user_reject" } }
    var stoppedAtPrompt: Int { count { $0.source == "user_abort" } }
    var answeredByYou: Int { count(where: \.byPerson) }
    var byRules: Int { count { !$0.byPerson && !$0.byAutoMode && $0.source == "config" && $0.reasonType == "rule" } }
    var byMode: Int { count { !$0.byPerson && !$0.byAutoMode && $0.source == "config" && $0.reasonType == "mode" } }
    var byAutoMode: Int { count { $0.byAutoMode && $0.accepted } }
    var refusedByAutoMode: Int { count { $0.byAutoMode && !$0.accepted } }
    var byHook: Int { count { !$0.byPerson && !$0.byAutoMode && ($0.source == "hook" || $0.reasonType == "hook") } }
    var other: Int { total - answeredByYou - byRules - byMode - byAutoMode - refusedByAutoMode - byHook }

    mutating func add(_ source: PermissionSource) { decisions[source.key, default: 0] += 1 }
}

/// The rule Claude Code itself saves when a person answers a Bash prompt with "Yes, and don't ask again for: …".
///
/// Read from the 2.1.294 binary (the dialog's seed and its refinement, @215649111; depth table `nbn` @195153561): the
/// command's first word, then the words after it up to a flag, a path-like word — one with a `/`, or `name.ext` — or a
/// URL, at most two words in all; three for `docker`, `kubectl` and `dotnet`, four for `gcloud`, `aws` and `az`, six for
/// `gcloud compute` and `gcloud beta`. Leading `VAR=value` assignments are kept. A command that starts with a wrapper —
/// a shell, `sudo`, `env`, `xargs`, `timeout`… — gets an exact rule instead, which is no prefix. So `npm test` saves
/// `npm test *`, `npm run build` saves `npm run *`, `git commit -m "x"` saves `git commit *`, `docker compose up -d`
/// saves `docker compose up *`, `python3 a.py` saves `python3 *`.
///
/// A compound command is split as Claude Code splits it, on `&&`, `||`, `;`, `|` and newlines, and a `cd` is dropped;
/// each part is a rule of its own, at most five, as the binary caps them.
enum PromptPrefix {
    /// What `Bash(<prefix> *)` would carry for each part of `command`; empty where Claude Code would save no prefix.
    static func rules(for command: String) -> [String] {
        var out: [String] = []
        for simple in CommandReview.parse(command).commands {
            guard let rule = rule(words: simple.words), !out.contains(rule), !readOnly(rule) else { continue }
            out.append(rule)
            if out.count == 5 { break }
        }
        return out
    }

    /// A part Claude Code runs without asking — `git status`, `ls`, `cat` — needs no approval, so it gets no rule: the binary
    /// suggests one only for the parts that asked (`git status && npm test` saves `npm test *`). The list is the read-only
    /// one T93 keeps (`PromptRule.readOnlyCommands`).
    static func readOnly(_ rule: String) -> Bool {
        let words = rule.split(separator: " ").map(String.init)
        guard let first = words.first.map(CommandReview.commandName) else { return false }
        return PromptRule.readOnlyCommands.contains(first) || (first == "git" && words.count > 1 && PromptRule.readOnlyGit.contains(words[1]))
    }

    /// The prefix for one simple command, or nil.
    static func rule(words: [CommandReview.Word]) -> String? {
        var rest = words[...]
        var assignments: [String] = []
        while let w = rest.first, CommandReview.isAssignment(w) {
            guard keepsAssignment(w.raw) else { return nil }
            assignments.append(w.raw); rest = rest.dropFirst()
        }
        guard let command = rest.first, !command.expands, !command.text.isEmpty, !command.text.contains("=") else { return nil }
        let name = CommandReview.commandName(command.text)
        guard !wrappers.contains(name), !["cd", "pushd", "popd"].contains(name) else { return nil }
        let following = rest.dropFirst()
        var depth = depths[name] ?? 2
        if name == "gcloud", let next = following.first?.text, next == "compute" || next == "beta" { depth = 6 }
        // `export ANTHROPIC_API_KEY=sk-ant-…`: the word after a declaration is an assignment, and only the leading ones
        // were held to `keepsAssignment` — so a token a person approved, or anyone refused, went into the session cache
        // as a prefix, onto the inspector's "You allowed most" line, and would have been offered as a rule (found by the
        // hunt of 2026-10-10). A declaration keeps its bare name, and no word that assigns is part of any prefix.
        if declarations.contains(name) { depth = 1 }
        var taken = [command.text]
        for w in following {
            guard taken.count < depth, !w.expands, !w.text.isEmpty, !w.text.hasPrefix("-"), !w.text.contains("/"),
                  !w.text.contains("://"), !w.text.contains("="), !isFileName(w.text) else { break }
            // A long word with a digit in it is not a subcommand — `printf ghp_…`, `sometool <key>` — and the part gets no
            // prefix, as it does for an assignment that is not kept: its prompts still count, under no rule.
            guard !readsAsToken(w.text) else { return nil }
            taken.append(w.text)
        }
        return (assignments + taken).joined(separator: " ")
    }

    /// The shell's own declarations, whose arguments are `NAME=value` words.
    static let declarations: Set<String> = ["export", "declare", "typeset", "readonly", "local"]

    /// Longer than the longest value `keepsAssignment` keeps, and carrying a digit: what a key or a token looks like where
    /// a subcommand is expected. `put-bucket-lifecycle-configuration` is long and has none.
    static func readsAsToken(_ word: String) -> Bool {
        word.count > 24 && word.contains(where: \.isNumber)
    }

    /// Whether a leading `VAR=value` may stay in a prefix the index keeps. Claude Code's own rule keeps the assignment
    /// whole, so `GITHUB_TOKEN=ghp_… gh pr create` would have put a token in Herdway's session cache, and T93 would have
    /// offered to write it into a settings file (found by the independent review, 2026-10-09). Kept only when the name
    /// names no secret and the value is a short plain word — `NODE_ENV=test`, `RUST_LOG=debug`; any other assignment
    /// leaves its part with no prefix: its prompts still count, under no rule.
    static func keepsAssignment(_ raw: String) -> Bool {
        guard let eq = raw.firstIndex(of: "=") else { return false }
        let name = raw[..<eq].uppercased()
        let value = raw[raw.index(after: eq)...]
        guard !secretNames.contains(where: { name.contains($0) }) else { return false }
        return value.count <= 24 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }
    static let secretNames = ["TOKEN", "KEY", "SECRET", "PASS", "AUTH", "CREDENTIAL", "COOKIE", "SESSION", "PRIVATE"]

    /// The commands Claude Code gives an exact rule, never a prefix (`C_e` @195268113).
    static let wrappers: Set<String> = ["sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "cmd", "powershell", "pwsh", "env",
                                        "xargs", "command", "builtin", "noglob", "nice", "stdbuf", "nohup", "timeout", "time", "watch",
                                        "ionice", "chrt", "setsid", "taskset", "strace", "ltrace", "script", "flock", "unshare",
                                        "nsenter", "sudo", "doas", "pkexec", "su", "runuser"]
    static let depths: [String: Int] = ["docker": 3, "kubectl": 3, "dotnet": 3, "gcloud": 4, "aws": 4, "az": 4]

    /// `a.py`, `config.json`: a word that names a file stops the prefix.
    private static func isFileName(_ word: String) -> Bool {
        guard let dot = word.lastIndex(of: "."), dot != word.startIndex else { return false }
        let ext = word[word.index(after: dot)...]
        return !ext.isEmpty && ext.allSatisfy { $0.isLetter || $0.isNumber }
    }
}

/// The tool definitions Claude Code deferred, and the ones it sent, on a session's first request (RECORD_PLAN T94).
struct DeferredToolNames: Codable, Hashable, Sendable {
    /// Names whose definitions went out in full.
    var sent: [String] = []
    /// Names announced without a definition — tool search loads them when the model asks.
    var deferred: [String] = []

    /// The most names kept of each.
    static let limit = 200
}
