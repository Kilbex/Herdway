import Foundation

// MARK: - The rule that ends a repeated prompt (RECORD_PLAN T93)
//
// From build 2.1.294 Claude Code records who answered every permission prompt (`permissionDecision`, T90), and its own
// "Yes, and don't ask again" answer writes a prefix rule — `Bash(npm test *)` — into the project's
// `.claude/settings.local.json`. A person who approved the same command again and again either never took that answer
// or found that it did not last (claude-code issues 21080, 29400 and 6850; plan X13). The Doctor offers the same rule,
// in the same file and the same spelling, through the preview, backup and Undo every other change has, and then counts
// the prompts of the sessions that follow — whether the rule takes is Claude Code's to decide, not Herdway's (L29).
//
// Everything said here about Claude Code was read from the 2.1.294 binary's strings, never by running it: the rule
// grammar (`p3e`, `jn`, `Tn` @183811000–183812400; `Hat`, `bJ` @184795786), the matcher (`l9` @195276102), the settings
// writer (`ps` @188485227), the local-settings root (`QJt`, `bL` @185011802; `zn`, `dt` @185967000), the global git
// excludes (`ESr` @186023895), the read-only check (`CYe` @195249360) and auto mode's list of allow rules that skip its
// checks (`eIn`, `tIn` @188392669).

enum PromptRule {
    // MARK: The switch the plan's stop rule asks for

    /// The hidden preference that lets the Doctor offer the rule. Off unless set: the plan holds T93 until a tester who
    /// runs Claude Code's default mode has tried it (RECORD_PLAN T93, stop rule), and the one Mac it was built on runs
    /// bypass or auto mode, where a person answers almost nothing (R5: 2 of 4,055 tool results). `defaults write
    /// com.github.Kilbex.herdway herdway.offerPromptRules -bool YES`, or `-herdway.offerPromptRules YES` at launch, turns it on.
    /// Only the offer waits: the change's preview, write and Undo work either way.
    static let offerKey = "herdway.offerPromptRules"
    static var offeredByDefaults: Bool { UserDefaults.standard.bool(forKey: offerKey) }

    // MARK: When a prompt counts as repeated

    /// The window the title names. Thirty days is Claude Code's own default retention (`cleanupPeriodDays`), so on a
    /// Mac that never changed it the window holds every transcript there is.
    static let windowDays = 30
    /// Three approvals across two sessions, the plan's threshold: one session that runs the tests three times is one
    /// sitting, not a habit. Unmeasured here — this Mac holds two answered prompts in all (R5).
    static let minimumApprovals = 3
    static let minimumSessions = 2
    /// At most this many rules offered per project, the most approved first, so a project with a dozen candidates shows
    /// the three that cost the most answers rather than a page of cards. The rest come forward as these are taken or
    /// set aside.
    static let perProject = 3

    // MARK: Claude Code's rule grammar (2.1.294)

    /// One permission rule as Claude Code reads it. `content` nil is the whole tool: `Bash`, `Bash()` and `Bash(*)` all
    /// read that way (`jn` @183811700).
    struct Rule: Hashable, Sendable {
        var tool: String
        var content: String?
    }

    /// Reads a rule the way Claude Code does (`p3e`, `jn`): the first `(` and the last `)` that a backslash does not
    /// escape; nothing before the `(` may be a parenthesis, and the `)` must end the text; `\(`, `\)` and `\\` in the
    /// content are unescaped. Nil for a malformed rule, which Claude Code turns into a tool name nothing has — so it
    /// matches nothing.
    static func parse(_ text: String) -> Rule? {
        let s = Array(text.unicodeScalars)
        func escaped(_ i: Int) -> Bool {
            var n = 0, j = i - 1
            while j >= 0, s[j] == "\\" { n += 1; j -= 1 }
            return n % 2 == 1
        }
        let open = s.indices.first { s[$0] == "(" && !escaped($0) }
        let close = s.indices.last { s[$0] == ")" && !escaped($0) }
        if open == nil && close == nil { return Rule(tool: alias(text), content: nil) }
        guard let open, let close, close > open, close == s.count - 1 else { return nil }
        let tool = String(String.UnicodeScalarView(s[..<open]))
        guard !tool.isEmpty, !tool.contains("("), !tool.contains(")") else { return nil }
        let raw = String(String.UnicodeScalarView(s[(open + 1)..<close]))
        if raw.isEmpty || raw == "*" { return Rule(tool: alias(tool), content: nil) }
        return Rule(tool: alias(tool), content: unescape(raw))
    }

    /// Claude Code's escaping of rule content (`f` @183810317): `\`, `(` and `)`, each behind a backslash.
    static func escape(_ content: String) -> String {
        content.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "(", with: "\\(")
            .replacingOccurrences(of: ")", with: "\\)")
    }

    /// The reverse (`tyo`): `\(` and `\)` first, then `\\`.
    static func unescape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\(", with: "(")
            .replacingOccurrences(of: "\\)", with: ")")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// A rule as Claude Code writes it (`Tn`): the tool alone for the whole tool, `Tool(escaped content)` otherwise.
    static func render(_ rule: Rule) -> String {
        rule.content.map { "\(rule.tool)(\(escape($0)))" } ?? rule.tool
    }

    /// Tool names Claude Code reads under their current name (`Tl` @183809300).
    static let aliases: [String: String] = ["Task": "Agent", "KillShell": "TaskStop", "KillBash": "TaskStop",
                                            "ListPeers": "ListAgents", "Brief": "SendUserMessage",
                                            "ListMcpResources": "ListMcpResourcesTool", "ReadMcpResource": "ReadMcpResourceTool",
                                            "ReadMcpResourceDir": "ReadMcpResourceDirTool"]
    static func alias(_ tool: String) -> String { aliases[tool] ?? tool }

    /// The rule for a prefix in the spelling Claude Code's own "don't ask again" writes (`XFn` @184796990,
    /// `{type:"addRules", rules:[{toolName:"Bash", ruleContent:"npm test *"}]}`): the prefix, a space and a star —
    /// never the older `:*` — escaped as Claude Code escapes it.
    static func allowRule(for prefix: String) -> String { render(Rule(tool: "Bash", content: prefix + " *")) }

    /// How Claude Code reads a Bash rule's content (`Hat` @184796426).
    enum Pattern: Hashable, Sendable {
        /// `npm test:*`, the older spelling: the prefix alone, or followed by a space and anything.
        case prefix(String)
        /// Any other `*` a backslash does not escape: a glob over the whole command.
        case wildcard(String)
        /// Anything else: the command exactly.
        case exact(String)
    }

    static func pattern(_ content: String) -> Pattern {
        // `/^(.+):\*$/`: at least one character before `:*`, none of them a line break.
        if content.hasSuffix(":*") {
            let head = String(String.UnicodeScalarView(content.unicodeScalars.dropLast(2)))
            if !head.isEmpty, !head.unicodeScalars.contains(where: { "\n\r\u{2028}\u{2029}".unicodeScalars.contains($0) }) {
                return .prefix(head)
            }
            return .exact(content)
        }
        return hasUnescapedStar(content) ? .wildcard(content) : .exact(content)
    }

    /// Whether `rule` lets Bash run `command` — or, for an ask or deny rule, whether it decides `command` — as Claude
    /// Code's matcher reads it (`l9` @195276102):
    /// - `Bash`, `Bash()` and `Bash(*)`: every command.
    /// - `X:*`: `X`, or `X` followed by a space and anything; a run of spaces and tabs counts as one.
    /// - a `*` no backslash escapes: a glob over the whole command, in which a trailing ` *` that is the only star also
    ///   matches the command without it — `npm test *` matches `npm test`, and not `npm testing`.
    /// - anything else: the command exactly.
    ///
    /// A prefix or a glob never matches a compound command: Claude Code checks each part of `a && b` on its own.
    static func matches(_ rule: String, command: String) -> Bool {
        guard let parsed = parse(rule), parsed.tool == "Bash" else { return false }
        guard let content = parsed.content else { return true }
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        switch pattern(content) {
        case .exact(let exact):
            return exact == command
        case .prefix(let prefix):
            guard !isCompound(command) else { return false }
            let p = collapsed(prefix), c = collapsed(command)
            return c == p || c.hasPrefix(p + " ") || c == "xargs " + p || c.hasPrefix("xargs " + p + " ")
        case .wildcard(let glob):
            guard !isCompound(command) else { return false }
            return globMatches(glob, command) || (endsWithUnescapedStar(glob) && globMatches("xargs " + glob, command))
        }
    }

    /// Claude Code's glob (`bJ` with whitespace runs collapsed): `\*` is a star and `\\` a backslash; `/**/` stands for
    /// any number of folders; every other `*` for any text, line breaks included.
    static func globMatches(_ glob: String, _ command: String) -> Bool {
        guard !glob.unicodeScalars.contains("\u{0}") else { return false }
        enum Token: Equatable { case char(Unicode.Scalar), star, escapedStar, escapedBackslash }
        let g = Array(collapsed(glob.trimmingCharacters(in: .whitespacesAndNewlines)).unicodeScalars)
        var tokens: [Token] = []
        var i = 0
        while i < g.count {
            if g[i] == "\\", i + 1 < g.count, g[i + 1] == "*" { tokens.append(.escapedStar); i += 2; continue }
            if g[i] == "\\", i + 1 < g.count, g[i + 1] == "\\" { tokens.append(.escapedBackslash); i += 2; continue }
            tokens.append(g[i] == "*" ? .star : .char(g[i]))
            i += 1
        }
        let stars = tokens.filter { $0 == .star }.count
        // A trailing " *" that is the only star also matches the command without it.
        let optionalTail = stars == 1 && tokens.count >= 2 && tokens[tokens.count - 1] == .star && tokens[tokens.count - 2] == .char(" ")
        let end = optionalTail ? tokens.count - 2 : tokens.count
        var regex = ""
        var k = 0
        while k < end {
            switch tokens[k] {
            case .char("/"):
                // `/**/`, once or more: any number of folders.
                var j = k + 1, groups = 0
                while j + 2 < end, tokens[j] == .star, tokens[j + 1] == .star, tokens[j + 2] == .char("/") { groups += 1; j += 3 }
                if groups > 0 { regex += "/(?:.*/)?"; k = j; continue }
                regex += "/"
            case .char(let c): regex += NSRegularExpression.escapedPattern(for: String(c))
            case .star: regex += ".*"
            case .escapedStar: regex += "\\*"
            case .escapedBackslash: regex += "\\\\"
            }
            k += 1
        }
        if optionalTail { regex += "( .*)?" }
        guard let expression = try? NSRegularExpression(pattern: "^" + regex + "$", options: [.dotMatchesLineSeparators]) else { return false }
        let c = collapsed(command)
        let whole = NSRange(c.startIndex..., in: c)
        return expression.firstMatch(in: c, range: whole)?.range == whole
    }

    /// Runs of spaces and tabs as one space, as Claude Code's matcher compares them.
    static func collapsed(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var inRun = false
        for c in text.unicodeScalars {
            if c == " " || c == "\t" {
                if !inRun { out.append(" ") }
                inRun = true
            } else {
                out.append(c)
                inRun = false
            }
        }
        return String(out)
    }

    /// Whether a shell would run more than one command: `a && b`, `a; b`, `a | b`. Prefix and glob rules never match one.
    static func isCompound(_ command: String) -> Bool { CommandReview.parse(command).commands.count > 1 }

    static func hasUnescapedStar(_ text: String) -> Bool {
        let s = Array(text.unicodeScalars)
        for i in s.indices where s[i] == "*" {
            var n = 0, j = i - 1
            while j >= 0, s[j] == "\\" { n += 1; j -= 1 }
            if n % 2 == 0 { return true }
        }
        return false
    }

    /// `Tbr`: the glob, trailing whitespace aside, ends in a star no backslash escapes.
    static func endsWithUnescapedStar(_ text: String) -> Bool {
        var s = Array(text.unicodeScalars)
        while let last = s.last, last == " " || last == "\t" || last == "\n" || last == "\r" { s.removeLast() }
        guard s.last == "*" else { return false }
        var n = 0, j = s.count - 2
        while j >= 0, s[j] == "\\" { n += 1; j -= 1 }
        return n % 2 == 0
    }

    /// The prefix a content allows with anything after it — `npm test:*`, and `npm test *` when that star is its only
    /// one — or nil for any other content.
    static func prefixForm(_ content: String) -> String? {
        switch pattern(content) {
        case .prefix(let p):
            return collapsed(p).trimmingCharacters(in: .whitespaces)
        case .wildcard(let w):
            let t = collapsed(w.trimmingCharacters(in: .whitespacesAndNewlines))
            guard t.hasSuffix(" *"), t.filter({ $0 == "*" }).count == 1 else { return nil }
            return String(t.dropLast(2)).trimmingCharacters(in: .whitespaces)
        case .exact:
            return nil
        }
    }

    /// Whether two rules allow the same commands, so a rule already in the file is not written again. Claude Code's own
    /// writer compares canonical spellings (`Tn(jn(…))`, `ps` @188485227); its matcher also reads `X:*` and `X *` alike,
    /// and a run of spaces as one, so those count as present too.
    static func isEquivalent(_ a: String, _ b: String) -> Bool {
        let ra = parse(a), rb = parse(b)
        if (ra.map(render) ?? a) == (rb.map(render) ?? b) { return true }
        guard let ra, let rb, ra.tool == rb.tool, let ca = ra.content, let cb = rb.content,
              let pa = prefixForm(ca), let pb = prefixForm(cb) else { return false }
        return pa == pb
    }

    /// The rule in a settings file's `permissions.allow` that `rule` is equivalent to, if any.
    static func equivalentRule(to rule: String, inSettingsText text: String) -> String? {
        guard let object = JSONC.parse(Data(text.utf8)) as? [String: Any] else { return nil }
        return RuleFile(path: "", object: object).allow.first { isEquivalent($0, rule) }
    }

    // MARK: Which prefixes are never offered

    /// Why a prefix is never offered. Checked in this order; the first that applies is the reason.
    enum Exclusion: String, CaseIterable, Sendable {
        /// Not plain words: quoting, an expansion, a glob, a redirect, a heredoc, or more than one command. A rule is text
        /// Claude Code compares with what it is asked to run, and none of these reads the same afterwards.
        case notPlainWords
        /// `rm`, `sudo`, `doas`, `curl` and `wget`: a delete, a change of user, a download (RECORD_PLAN T93).
        case namedCommand
        /// `git push`, which publishes with or without `--force`.
        case gitPush
        /// A command Claude Code runs without asking in its read-only forms. A prompt for one was a prompt for a form it did
        /// not take for read-only — `find -delete`, `cat` of a file outside the project — and the rule would allow that too.
        case readOnly
        /// A rule Claude Code's own auto mode lists among the allow rules that skip its checks — an interpreter, a shell,
        /// `npm run`, `npx`, `ssh`, `env`, `xargs` (`eIn`, `tIn` @188392669) — or a bare `git`, the broad rule plan §7
        /// names as one Herdway does not write.
        case broad
        /// The prefix, or the prefix with arguments after it, is a command worth a look (T91): `git reset` can be
        /// `git reset --hard`, `chmod` can be `chmod -R`, `npm` can be `npm publish`. The rule would allow those too.
        case commandWorthALook
    }

    /// Claude Code 2.1.294 runs these without asking when it judges the form read-only: a short list from its read-only
    /// check (`CYe`, the flag tables beside it @195234656, and the `ls`, `cd` and `find` rules @195251370).
    static let readOnlyCommands: Set<String> = ["ls", "cat", "pwd", "echo", "head", "tail", "wc", "which", "grep", "rg", "find"]
    static let readOnlyGit: Set<String> = ["status", "log", "diff", "show"]
    static let namedCommands: Set<String> = ["rm", "sudo", "doas", "curl", "wget"]
    /// Auto mode's list of commands whose allow rules skip its checks (`Uno` @188392700).
    static let autoModeUnchecked = ["python", "python3", "python2", "node", "deno", "tsx", "ruby", "perl", "php", "lua", "npx",
                                    "bunx", "npm run", "yarn run", "pnpm run", "bun run", "bash", "sh", "ssh", "zsh", "fish",
                                    "eval", "exec", "env", "xargs", "sudo"]
    /// Arguments that turn a prefix into one of T91's kinds, appended in turn. A rule allows the prefix followed by
    /// anything, so a prefix any of these completes is a rule for a command T91 lists.
    static let completions = ["", "-rf x", "reset --hard", "--hard", "clean -f", "-f", "push --force", "--force", "branch -D x",
                              "-D x", "-9 1", "-R 755 x", "write x y z", "load x", "publish", "upload", "push",
                              "-c 'DROP TABLE x'", "x /etc/x", "/etc/x", "\"$(curl x)\"", "<(curl x)"]

    /// Why `prefix` is never offered, or nil when it may be. `project` and `home` place the targets `CommandReview`
    /// reads, which decide no kind here: only whether one is reached.
    ///
    /// Broader than the plan's list on purpose, and from the plan's own rules: a prefix rule allows the prefix followed by
    /// anything, so "never a rule for a command T91 lists" is a question about every completion of it, and plan §7's
    /// "no broad allow rules" is answered by the list Claude Code's own auto mode keeps for exactly that.
    static func exclusion(of prefix: String, project: String?, home: String) -> Exclusion? {
        let script = CommandReview.parse(prefix)
        guard script.commands.count == 1, script.substitutions.isEmpty, let command = script.commands.first,
              command.redirects.isEmpty, command.heredoc == nil, !command.words.isEmpty,
              command.words.allSatisfy(isPlain), command.words.map(\.text).joined(separator: " ") == prefix else { return .notPlainWords }
        var words = command.words[...]
        while let w = words.first, CommandReview.isAssignment(w) { words = words.dropFirst() }
        guard let first = words.first else { return .notPlainWords }
        let name = CommandReview.commandName(first.text)
        let rest = words.dropFirst().map(\.text)
        if namedCommands.contains(name) { return .namedCommand }
        if name == "git", rest.first == "push" { return .gitPush }
        if readOnlyCommands.contains(name) || (name == "git" && rest.first.map(readOnlyGit.contains) == true) { return .readOnly }
        let bare = words.map(\.text).joined(separator: " ")
        if (name == "git" && rest.isEmpty) || autoModeSkipsChecks(prefix + " *") || autoModeSkipsChecks(bare + " *") { return .broad }
        for completion in completions {
            let probe = completion.isEmpty ? prefix : prefix + " " + completion
            if !CommandReview.review(probe, cwd: project, project: project, home: home).isEmpty { return .commandWorthALook }
        }
        return nil
    }

    /// A word a shell reads as itself: no quoting, no expansion, no glob, no `~`.
    private static func isPlain(_ w: CommandReview.Word) -> Bool {
        !w.text.isEmpty && w.raw == w.text && !w.expands && w.substitutions.isEmpty && !w.text.hasPrefix("~")
            && !w.text.contains(where: { "*?[]{}!".contains($0) })
    }

    /// Whether Claude Code's auto mode would list a Bash allow rule with this content among the rules that skip its
    /// checks (`tIn` with `Uno`): the command itself, `X:*`, `X *`, `X*`, or `X` followed by a flag and a star.
    static func autoModeSkipsChecks(_ content: String) -> Bool {
        let o = content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if o == "*" { return true }
        for t in autoModeUnchecked {
            if o == t || o == t + ":*" || o == t + " *" || o == t + "*" { return true }
            if o.hasPrefix(t + " "), o.hasSuffix("*") {
                let rest = String(o.dropFirst(t.count + 1))
                if rest.hasPrefix("-"), !(t.hasPrefix("python") && rest.range(of: #"^-m\s+\w+\.[\w.]+(\s*:|\s+)\*$"#, options: .regularExpression) != nil) {
                    return true
                }
            }
        }
        return false
    }

    /// The spellings of a prefix an existing rule is tested against: as written, and without the `VAR=value` words in
    /// front, which Claude Code strips before matching (`i_`, and all of them for deny and ask rules).
    static func commandForms(_ prefix: String) -> [String] {
        let words = prefix.split(separator: " ").map(String.init)
        let bare = words.drop { w in CommandReview.isAssignment(CommandReview.Word(text: w, raw: w)) }.joined(separator: " ")
        return bare.isEmpty || bare == prefix ? [prefix] : [prefix, bare]
    }

    // MARK: Where Claude Code keeps a project's local settings

    /// The folder whose `.claude/settings.local.json` Claude Code reads for a session started in `project`, and writes
    /// its own "don't ask again" rules to (`bL` @185011802): the canonical git root — found by walking up for `.git`, a
    /// linked worktree's `.git` file followed back to the main checkout — unless there is none, it is the home folder,
    /// or it, its `.git` or its `.claude` belongs to another user; then the project folder itself.
    static func settingsRoot(for project: String, home: String = FS.home.path) -> String {
        let folder = ProjectAssembler.normalize(project)
        guard let git = gitRoot(from: folder) else { return folder }
        let root = canonicalRoot(git)
        if samePlace(root, folder) || samePlace(root, home) || !ownedByYou(root) { return folder }
        return ProjectAssembler.normalize(root)
    }

    private static func isBlockedFolder(_ path: String) -> Bool {
        GitLocator.folderAccess(path) != nil || FolderAccessProbe.shared.reasonToSkip(path: path) != nil
    }

    /// The nearest folder at or above `folder` holding a `.git` folder or file (`zn` @185967300).
    /// Respects protected folder access and uses `GuardedIO` so unconsented TCC folders or stalled mounts
    /// cannot hang live polling or trigger surprise dialogs.
    static func gitRoot(from folder: String) -> String? {
        var dir = URL(fileURLWithPath: folder).standardizedFileURL.path
        while true {
            if isBlockedFolder(dir) { return nil }
            let dotGit = (dir as NSString).appendingPathComponent(".git")
            let check = GuardedIO.isDirectory(dotGit)
            if check.exists == true || check.attempt.outcome.isOK { return dir }
            if case .timedOut = check.attempt.outcome { return nil }
            if case .skipped = check.attempt.outcome { return nil }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { return nil }
            dir = parent
        }
    }

    /// A linked worktree's main checkout, as Claude Code finds it (`dt`, `Xn` @185968900): the `.git` file names the
    /// worktree's git folder, whose `commondir` leads to the repository's `.git` and whose `gitdir` must lead back here.
    /// Any step that does not hold leaves the root where it was — a submodule, a hand-made `.git` file, a moved worktree.
    static func canonicalRoot(_ root: String) -> String {
        if isBlockedFolder(root) { return root }
        let dotGit = (root as NSString).appendingPathComponent(".git")
        guard GuardedIO.isDirectory(dotGit).exists == false,
              let text = GuardedIO.readString(URL(fileURLWithPath: dotGit), maxBytes: 4_096).text else { return root }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("gitdir:") else { return root }
        let worktreeGit = resolve(String(line.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespaces), against: root)
        guard !isBlockedFolder(worktreeGit),
              let common = firstLine(of: (worktreeGit as NSString).appendingPathComponent("commondir")) else { return root }
        let commonDir = resolve(common, against: worktreeGit)
        guard !isBlockedFolder(commonDir),
              (worktreeGit as NSString).deletingLastPathComponent == (commonDir as NSString).appendingPathComponent("worktrees"),
              let back = firstLine(of: (worktreeGit as NSString).appendingPathComponent("gitdir")),
              realPath(resolve(back, against: worktreeGit)) == (realPath(root) as NSString).appendingPathComponent(".git") else { return root }
        if (commonDir as NSString).lastPathComponent != ".git" {
            // A bare repository's worktree: the repository folder itself, unless it is a checkout of its own.
            let nested = GuardedIO.isDirectory((commonDir as NSString).appendingPathComponent(".git"))
            return (nested.exists == true || nested.attempt.outcome.isOK) ? root : commonDir
        }
        return (commonDir as NSString).deletingLastPathComponent
    }

    private static func resolve(_ path: String, against base: String) -> String {
        URL(fileURLWithPath: path.hasPrefix("/") ? path : (base as NSString).appendingPathComponent(path)).standardizedFileURL.path
    }

    private static func firstLine(of path: String) -> String? {
        guard !isBlockedFolder(path),
              let text = GuardedIO.readString(URL(fileURLWithPath: path), maxBytes: 4_096).text else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    private static func realPath(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }

    private static func samePlace(_ a: String, _ b: String) -> Bool {
        ProjectAssembler.normalize(a) == ProjectAssembler.normalize(b) || realPath(a) == realPath(b)
    }

    /// Claude Code keeps the store at the session's folder unless the root, its `.git` and its `.claude` (when there is
    /// one) all belong to the user running it (`Oxs`): a repository someone else owns is not written into.
    private static func ownedByYou(_ root: String) -> Bool {
        let me = geteuid()
        var st = stat()
        guard stat(root, &st) == 0, st.st_uid == me else { return false }
        guard lstat((root as NSString).appendingPathComponent(".git"), &st) == 0, st.st_uid == me else { return false }
        if lstat((root as NSString).appendingPathComponent(".claude"), &st) == 0, st.st_uid != me { return false }
        return true
    }

    /// `<root>/.claude/settings.local.json`.
    static func localSettingsFile(in root: String) -> String {
        ((root as NSString).appendingPathComponent(".claude") as NSString).appendingPathComponent("settings.local.json")
    }

    /// The folder a project's local settings file belongs to: `<root>` of `<root>/.claude/settings.local.json`.
    static func root(ofSettingsFile file: String) -> String {
        ProjectAssembler.normalize(((file as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent)
    }

    // MARK: The rules already in force

    /// One settings file's permission rules. A file Claude Code rejects holds none (`JSONC.strictObject`), and a
    /// `permissions` that is not an object, or a list that is not a list, holds none of that kind either.
    struct RuleFile {
        var path: String
        var allow: [String] = []
        var ask: [String] = []
        var deny: [String] = []

        init(path: String, object: [String: Any]?) {
            self.path = path
            let permissions = object?["permissions"] as? [String: Any]
            func list(_ key: String) -> [String] { (permissions?[key] as? [Any])?.compactMap { $0 as? String } ?? [] }
            allow = list("allow"); ask = list("ask"); deny = list("deny")
        }

        /// Every rule in the file, deny first: the order Claude Code checks them in.
        var all: [String] { deny + ask + allow }
    }

    // MARK: The finding

    /// One prefix a person kept approving in one project.
    struct Candidate: Hashable, Sendable {
        var prefix: String
        var approvals: Int
        /// Approvals in each session, oldest session first. A spawned run counts toward the session that started it.
        var perSession: [Int]
        var sessions: Int { perSession.count }
    }

    /// The prefixes approved at least `minimumApprovals` times across `minimumSessions` sessions in each project's last
    /// `windowDays` days, with no refusal of the same prefix in that window, most approved first.
    ///
    /// Only sessions that started inside the window count, so every approval they hold happened inside it and the title's
    /// "in the last 30 days" is true of each one. A session with no tally — any build before 2.1.294 — adds nothing.
    static func repeatedPrefixes(_ sessions: [SessionRecord], now: Date) -> [String: [Candidate]] {
        let since = now.addingTimeInterval(-Double(windowDays) * 86_400)
        let claude = sessions.filter { $0.agent == .claude }
        let top = topLevelSessionIDs(claude)
        let byID = Dictionary(claude.filter { !$0.isChild }.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        struct Tally { var started: Date; var approved: [String: Int] = [:]; var refused = Set<String>() }
        var byProject: [String: [String: Tally]] = [:]
        for r in claude {
            guard let tally = r.prompts, let started = r.startedAt, started >= since, started <= now,
                  !tally.approvedPrefixes.isEmpty || !tally.refusedPrefixes.isEmpty else { continue }
            let topID = top[r.sessionId] ?? r.sessionId
            let root = byID[topID]
            let path = (root?.projectPath).flatMap { $0.isEmpty ? nil : $0 } ?? r.projectPath
            guard !path.isEmpty else { continue }
            let project = ProjectAssembler.normalize(path)
            guard project != "/" else { continue }
            var t = byProject[project]?[topID] ?? Tally(started: root?.startedAt ?? started)
            for (prefix, n) in tally.approvedPrefixes where n > 0 { t.approved[prefix, default: 0] += n }
            for (prefix, n) in tally.refusedPrefixes where n > 0 { t.refused.insert(prefix) }
            byProject[project, default: [:]][topID] = t
        }
        var out: [String: [Candidate]] = [:]
        for (project, tallies) in byProject {
            let ordered = tallies.values.sorted { $0.started < $1.started }
            let refused = ordered.reduce(into: Set<String>()) { $0.formUnion($1.refused) }
            let prefixes = Set(ordered.flatMap(\.approved.keys)).subtracting(refused)
            let list = prefixes.compactMap { prefix -> Candidate? in
                let perSession = ordered.compactMap { $0.approved[prefix] }
                let approvals = perSession.reduce(0, +)
                guard approvals >= minimumApprovals, perSession.count >= minimumSessions else { return nil }
                return Candidate(prefix: prefix, approvals: approvals, perSession: perSession)
            }
            .sorted { $0.approvals != $1.approvals ? $0.approvals > $1.approvals : $0.prefix < $1.prefix }
            if !list.isEmpty { out[project] = list }
        }
        return out
    }

    /// Each Claude Code record's top-level session id: its own, or the one at the top of its parent chain. A spawned
    /// run's id is `<session>:agent-<id>` (`SessionIndexer.swift:1337`), so a parent the index no longer holds still
    /// names its session before the colon.
    static func topLevelSessionIDs(_ records: [SessionRecord]) -> [String: String] {
        let parent = Dictionary(records.compactMap { r in r.parentSessionId.map { (r.sessionId, $0) } }, uniquingKeysWith: { a, _ in a })
        let known = Set(records.filter { !$0.isChild }.map(\.sessionId))
        var out: [String: String] = [:]
        for r in records {
            var id = r.sessionId
            var hops = 0
            while let p = parent[id], hops < 32 { id = p; hops += 1 }
            if !known.contains(id), let colon = id.firstIndex(of: ":") { id = String(id[..<colon]) }
            out[r.sessionId] = id
        }
        return out
    }

    /// `prompts.repeated.<project>.<prefix>` for every candidate that survives the exclusions and is decided by no
    /// rule already in force (RECORD_PLAN T93). Pure apart from the settings files `read` returns and the root `root`
    /// resolves; `offer` is the stop rule's switch, so a test can hold both sides of it.
    ///
    /// - Parameters:
    ///   - userSettings: Claude Code's user-scope files, as `ClaudeConfig` read them.
    ///   - read: one settings file, strictly, as Claude Code reads it; nil when absent or rejected.
    ///   - exists: whether a file is there at all — one Claude Code rejects is still there, and is not "created".
    ///   - root: where Claude Code keeps a project's local settings (`settingsRoot(for:home:)`).
    static func findings(sessions: [SessionRecord], userSettings: [(path: String, object: [String: Any])], offer: Bool,
                         now: Date = Date(), home: String = FS.home.path,
                         read: (String) -> [String: Any]? = { JSONC.strictObject(at: URL(fileURLWithPath: $0)) },
                         exists: (String) -> Bool = { FS.exists(URL(fileURLWithPath: $0)) },
                         root: ((String) -> String)? = nil) -> [DoctorFinding] {
        guard offer else { return [] }
        let candidates = repeatedPrefixes(sessions, now: now)
        guard !candidates.isEmpty else { return [] }
        let userFiles = userSettings.map { RuleFile(path: $0.path, object: $0.object) }
        var out: [DoctorFinding] = []
        // Two folders of one repository share its local file: the same rule for it is offered once.
        var offeredWrites = Set<String>()
        for project in candidates.keys.sorted() {
            let settingsRoot = root?(project) ?? self.settingsRoot(for: project, home: home)
            let target = localSettingsFile(in: settingsRoot)
            // The pooled scopes for a session in `project`: Claude Code reads the project's settings.json at the session's
            // folder, the local file at the root and — while the two differ — the one at the folder as well. The root's
            // settings.json is read too, so a rule kept there is never offered twice.
            var paths: [String] = []
            for p in [(project as NSString).appendingPathComponent(".claude/settings.json"),
                      (project as NSString).appendingPathComponent(".claude/settings.local.json"),
                      (settingsRoot as NSString).appendingPathComponent(".claude/settings.json"), target] where !paths.contains(p) {
                paths.append(p)
            }
            let projectFiles = paths.map { RuleFile(path: $0, object: read($0)) }
            let files = userFiles + projectFiles
            let creates = !exists(target)
            var offered = 0
            for c in candidates[project] ?? [] where offered < perProject {
                guard exclusion(of: c.prefix, project: project, home: home) == nil else { continue }
                let forms = commandForms(c.prefix)
                guard !files.contains(where: { f in f.all.contains { rule in forms.contains { matches(rule, command: $0) } } }) else { continue }
                let rule = allowRule(for: c.prefix)
                guard offeredWrites.insert(target + "\u{0}" + rule).inserted else { continue }
                out.append(DoctorFinding(
                    id: "prompts.repeated.\(DoctorEngine.stableID(project)).\(DoctorEngine.stableID(c.prefix))",
                    severity: .low, category: .config, agent: .claude,
                    title: PromptRuleCopy.title(prefix: c.prefix, approvals: c.approvals, sessions: c.sessions),
                    detail: PromptRuleCopy.detail(prefix: c.prefix, rule: rule, project: project, file: target, creates: creates),
                    evidence: [PromptRuleCopy.perSessionEvidence(c.perSession), PromptRuleCopy.filesEvidence(files.map(\.path))],
                    paths: paths.filter(exists),
                    fixes: [FixAction(label: PromptRuleCopy.label(prefix: c.prefix),
                                      kind: .claudePermissionAllow(settingsFile: target, rule: rule), projectPath: settingsRoot)],
                    reclaimBytes: nil, limitation: .agentHonoursRules))
                offered += 1
            }
        }
        return out
    }
}

// MARK: - The follow-up: prompts answered in the sessions after the rule

/// One session after a rule was added, and the prompts a person answered in it.
struct PromptSample: Codable, Hashable, Sendable {
    var sessionID: String
    var startedAt: Date
    var answered: Int
}

/// The prompt side of one change (T93): which sessions it follows, what they answered before, and the first sessions
/// after it.
///
/// Like `StartupWatch`, it compares two measured numbers and stops: one project's prompts answered per session before the
/// rule, and in the next three sessions after it. A session is kept once found, so a transcript Claude Code deletes does
/// not let a later session take its place; its count is read again on every pass while the transcript is there — a
/// session still running, or resumed later, goes on counting — and the last count read is kept when it is gone.
struct PromptWatch: Codable, Hashable, Sendable {
    /// The folder the rule's file belongs to. Sessions in it, or in a folder below it, are followed.
    var root: String
    /// Prompts a person answered in each of the last top-level sessions there that recorded prompts, oldest first.
    var baseline: [Int]
    /// Sessions already running when the change was made, left out on both sides: they started under the old rules
    /// and their count runs on past the change.
    var runningAtChange: [String]? = nil
    /// The first sessions after the change, at most `followed`, in the order they started.
    var after: [PromptSample] = []

    /// The window `StartupWatch` takes its baseline over, for the same reason: twelve recent sessions are this project
    /// as it is now, not as it was a month ago.
    static let sampleLimit = 12
    /// Three sessions after the change: one is an anecdote, and the plan names three (T93).
    static let followed = 3
    /// Fewer sessions than this before the change and there is nothing to compare with — a median of two is either.
    static let minimumComparable = 3

    /// The folder a change's rule applies to, or nil for a change that writes no allow rule.
    static func scope(for kind: FixKind) -> String? {
        guard case .claudePermissionAllow(let file, _) = kind else { return nil }
        return PromptRule.root(ofSettingsFile: file)
    }

    /// Top-level Claude Code sessions in `root` or below it that recorded prompts, each with the prompts a person
    /// answered in it and in every run it spawned. A tally with no decision in it — a build before 2.1.294 keeps only
    /// its refusals — recorded no prompts, and is no sample: counted, it read "not recorded" as zero and pulled the
    /// median before down (found by the independent review).
    static func answered(_ sessions: [SessionRecord], root: String) -> [(session: SessionRecord, answered: Int)] {
        let claude = sessions.filter { $0.agent == .claude }
        let top = PromptRule.topLevelSessionIDs(claude)
        var totals: [String: Int] = [:], recorded: [String: Int] = [:]
        for r in claude {
            if let tally = r.prompts {
                let rootID = top[r.sessionId] ?? r.sessionId
                totals[rootID, default: 0] += tally.answeredByYou
                recorded[rootID, default: 0] += tally.total
            }
        }
        return claude.compactMap { s in
            guard !s.isChild, !s.isSubagent, (recorded[s.sessionId] ?? 0) > 0, s.startedAt != nil, !s.projectPath.isEmpty else { return nil }
            let project = ProjectAssembler.normalize(s.projectPath)
            guard project == root || project.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
            return (s, totals[s.sessionId] ?? 0)
        }
    }

    /// What the sessions in scope answered until now. Nil when the change writes no rule.
    static func build(for kind: FixKind, sessions: [SessionRecord], at now: Date = Date(), running: [String] = []) -> PromptWatch? {
        guard let root = scope(for: kind) else { return nil }
        let open = Set(running)
        let before = answered(sessions, root: root)
            .filter { ($0.session.startedAt ?? .distantFuture) <= now && !open.contains($0.session.sessionId) }
            .sorted { ($0.session.startedAt ?? .distantPast, $0.session.sessionId) < ($1.session.startedAt ?? .distantPast, $1.session.sessionId) }
            .suffix(sampleLimit).map(\.answered)
        return PromptWatch(root: root, baseline: Array(before), runningAtChange: running.isEmpty ? nil : running)
    }

    /// The watch with the sessions found since the change: the counts of those already kept refreshed while their
    /// transcripts last, and new ones — started after the change and before any undo, not open at the change — added
    /// in the order they started until there are `followed`.
    func resolved(appliedAt: Date, undoneAt: Date?, sessions: [SessionRecord]) -> PromptWatch {
        var next = self
        let current = Dictionary(Self.answered(sessions, root: root).map { ($0.session.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        for i in next.after.indices { if let now = current[next.after[i].sessionID] { next.after[i].answered = now.answered } }
        let open = Set(runningAtChange ?? [])
        let kept = Set(next.after.map(\.sessionID))
        let fresh = current.values.filter { entry in
            guard let started = entry.session.startedAt, started > appliedAt, !open.contains(entry.session.sessionId),
                  !kept.contains(entry.session.sessionId) else { return false }
            return undoneAt.map { started < $0 } ?? true
        }
        .sorted { ($0.session.startedAt ?? .distantPast, $0.session.sessionId) < ($1.session.startedAt ?? .distantPast, $1.session.sessionId) }
        for entry in fresh where next.after.count < Self.followed {
            guard let started = entry.session.startedAt else { continue }
            next.after.append(PromptSample(sessionID: entry.session.sessionId, startedAt: started, answered: entry.answered))
        }
        next.after.sort { ($0.startedAt, $0.sessionID) < ($1.startedAt, $1.sessionID) }
        return next
    }
}

/// Where a rule's follow-up stands, in the words the change's card shows.
struct PromptFollowUp: Hashable, Sendable {
    enum Stage: Hashable, Sendable { case waiting, partial, done }

    var root: String
    /// Prompts answered in each session found after the change, in the order they started; at most three.
    var counts: [Int]
    var baseline: [Int]
    /// The change was undone, so no further session is waited for.
    var undone: Bool

    var stage: Stage { counts.isEmpty ? .waiting : counts.count < PromptWatch.followed ? .partial : .done }
    var isComparable: Bool { baseline.count >= PromptWatch.minimumComparable }
    /// The one median Herdway uses everywhere (`ContextForecast.median`).
    var medianBefore: Int? { isComparable ? ContextForecast.median(baseline) : nil }

    static func make(_ watch: PromptWatch?, undoneAt: Date?) -> PromptFollowUp? {
        guard let watch else { return nil }
        let counts = Array(watch.after.prefix(PromptWatch.followed).map(\.answered))
        // Undone with no session in between: there is nothing to wait for and nothing to show.
        if counts.isEmpty && undoneAt != nil { return nil }
        return PromptFollowUp(root: watch.root, counts: counts, baseline: watch.baseline, undone: undoneAt != nil)
    }

    var sentence: String { PromptRuleCopy.followUp(self) }
    var explanation: String { PromptRuleCopy.followUpExplanation(self) }
}

// MARK: - Words

/// Every sentence T93 shows, in one place so a test can read them all: the finding, its ⓘ, the change's effect, and the
/// follow-up. Second person, conclusion first; the rule is described by what it allows, never by what Claude Code is
/// expected to do next (L29), and nothing names a cause.
enum PromptRuleCopy {
    static func title(prefix: String, approvals: Int, sessions: Int) -> String {
        "You approved `\(prefix)` \(Format.count(approvals, "time")) across \(Format.count(sessions, "session")) in the last \(PromptRule.windowDays) days"
    }

    static func label(prefix: String) -> String { "Allow `\(prefix) *` in this project" }

    static func detail(prefix: String, rule: String, project: String, file: String, creates: Bool) -> String {
        let place = Format.projectName(project, fallback: "this project")
        let write = creates
            ? "Herdway creates \(FS.abbreviate(file)) with the rule in it, as Claude Code's own “don't ask again” does; Undo moves that file to the Trash."
            : "Herdway adds the rule to \(FS.abbreviate(file)), the file Claude Code's own “don't ask again” writes; it backs the file up first, and Undo restores it."
        return "In \(place), Claude Code asked before running `\(prefix)` and you allowed it each time. "
            + "The rule `\(rule)` lets it run commands that start with `\(prefix)` there without asking; any other command still asks. "
            + write + " "
            + "Then Herdway counts the prompts you answer in your next \(PromptWatch.followed) Claude Code sessions there: Claude Code, not Herdway, applies the rule, so that count is the only way to see it took."
    }

    /// The ⓘ beside the finding (`FindingLimitation.agentHonoursRules`).
    static let info = "Claude Code checks deny rules first, then ask rules, then allow rules, from your user and project settings together: a deny rule anywhere wins, and an allow rule cannot carve an exception out of it. "
        + "A prefix rule never matches a compound command; Claude Code checks each part of `a && b` on its own. "
        + "Herdway read your user settings and the project's settings files, not the managed settings an organisation can install. "
        + "Auto mode's “Review rules that skip checks” is Claude Code's own review of broad allow rules. "
        + "Whether a rule takes effect is Claude Code's decision; the prompts you answer afterwards are the only proof."

    static func perSessionEvidence(_ perSession: [Int]) -> String {
        "Approvals per session, oldest first: " + Format.list(perSession.map(String.init))
    }

    static func filesEvidence(_ paths: [String]) -> String {
        "Rules checked in " + Format.list(paths.map(FS.abbreviate)) + "; managed settings were not read"
    }

    /// What the preview says the change does.
    static func effect(rule: String, file: String, creates: Bool, inGit: Bool) -> String {
        let prefix = PromptRule.parse(rule)?.content.map { PromptRule.prefixForm($0) ?? $0 } ?? rule
        let allows = "The rule lets Claude Code run commands that start with `\(prefix)` in this project without asking; any other command still asks, and a deny or ask rule still comes first."
        guard creates else {
            return "Adds `\(rule)` to permissions.allow in \(FS.abbreviate(file)), where Claude Code's own “don't ask again” puts it. " + allows
        }
        let git = inGit
            ? " When Claude Code writes this file itself and git does not already ignore it, Claude Code keeps it out of git by adding `**/.claude/settings.local.json` to your global git excludes. Herdway changes no git setting, so the new file can show in git status; to keep it out of this repository, add that same line to its .gitignore."
            : ""
        return "Creates \(FS.abbreviate(file)) with `\(rule)` in permissions.allow — the file and the spelling Claude Code's own “don't ask again” writes. "
            + allows + git
    }

    /// The preview's effect when an equivalent rule is already in the file.
    static func alreadyAllowed(rule: String, existing: String?, file: String) -> String {
        guard let existing, existing != rule else {
            return "permissions.allow in \(FS.abbreviate(file)) already holds `\(rule)`, so nothing is added."
        }
        return "permissions.allow in \(FS.abbreviate(file)) already holds `\(existing)`, which Claude Code reads the same as `\(rule)`, so nothing is added."
    }

    /// "Measured over your next 3 Claude Code sessions in atlas-web", "1 of 3 sessions so far: 4 prompts",
    /// "Your next 3 sessions answered 4, 2 and 3 prompts; the median before was 11".
    static func followUp(_ f: PromptFollowUp) -> String {
        let n = PromptWatch.followed
        switch f.stage {
        case .waiting:
            return "Measured over your next \(n) Claude Code sessions in \(Format.projectName(f.root, fallback: "this project"))"
        case .partial:
            let counted = prompts(f.counts)
            return f.undone ? "Undone after \(Format.count(f.counts.count, "session")): \(counted)"
                            : "\(f.counts.count) of \(n) sessions so far: \(counted)"
        case .done:
            let head = "Your next \(n) sessions answered \(Format.list(f.counts.map(String.init))) prompts"
            guard let median = f.medianBefore else {
                return head + "; fewer than \(PromptWatch.minimumComparable) sessions before the change recorded prompts, so there is nothing to compare with"
            }
            return head + "; the median before was \(median)"
        }
    }

    /// "4 prompts", "1 prompt", "4 and 2 prompts".
    private static func prompts(_ counts: [Int]) -> String {
        counts.count == 1 ? Format.count(counts[0], "prompt") : Format.list(counts.map(String.init)) + " prompts"
    }

    /// The ⓘ beside the follow-up: what was counted, and what the count does not show.
    static func followUpExplanation(_ f: PromptFollowUp) -> String {
        let place = Format.projectName(f.root, fallback: "this project")
        let compared = f.isComparable
            ? "The median before is over the last \(Format.count(f.baseline.count, "session")) there that recorded prompts."
            : "Fewer than \(PromptWatch.minimumComparable) sessions there recorded prompts before the change, so there is nothing to compare with."
        return "Counted from Claude Code's own record of who answered each prompt, written from build 2.1.294: the first \(PromptWatch.followed) sessions in \(place) that started after the change, each with the runs it spawned, leaving out any session already open when the change was made. "
            + compared
            + " Fewer prompts afterwards does not show the rule was the reason, since sessions differ in what they run, but it is the only sign Herdway has that Claude Code applied it."
    }
}
