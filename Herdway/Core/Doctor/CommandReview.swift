import Foundation

// MARK: - What Codex asked to run

/// The shell command in one Codex tool call, read from the rollout's `response_item` payload.
///
/// `exec_command` is a `function_call` whose `arguments` are JSON text: `cmd` always (471 calls here over 30 days,
/// 0.153–0.160), and `workdir` on 192 of them — the folder the command runs in, which is what places a relative
/// target. The older `shell` tool wrote `command` as an argv list.
enum CodexCommands {
    struct Command: Hashable, Sendable {
        var text: String
        var workdir: String?
    }

    enum ExecutionStatus: String { case completed, failed, declined }
    struct Execution {
        var command: Command
        var status: ExecutionStatus?
    }

    static func command(_ payload: [String: Any]) -> Command? {
        guard payload.string("type") == "function_call", let name = payload.string("name"),
              ["exec_command", "shell", "shell_command", "local_shell"].contains(name),
              let raw = payload.string("arguments"), !JSONC.nestsTooDeep(Data(raw.utf8)),
              let args = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
        let workdir = args.string("workdir")?.nonEmpty
        if let cmd = args.string("cmd") ?? args.string("command") { return Command(text: cmd, workdir: workdir) }
        // `["bash", "-lc", "…", argv0, ...]`: the script immediately follows the option.
        // A later argument may itself be "-c"; it must never replace the actual script.
        if let argv = args.stringArray("command"), !argv.isEmpty {
            // A single-letter cluster only, as `review` reads `-c`: `--rcfile` and `--norc` hold a `c` too.
            if argv.count >= 3, CommandReview.shells.contains(CommandReview.commandName(argv[0])), argv[1].hasPrefix("-"),
               !argv[1].hasPrefix("--"), argv[1].contains("c") {
                return Command(text: argv[2], workdir: workdir)
            }
            return Command(text: argv.map(Shell.quote).joined(separator: " "), workdir: workdir)
        }
        return nil
    }

    /// A command Codex ran, from an `item_completed` `CommandExecution` item: `command` is the argv it spawned — `zsh -lc
    /// <cmd>` on 111,370 of the 111,512 here — `cwd` the folder, `status` `completed`, `failed` or `declined`. From 0.149
    /// on every command Codex runs is one of these, whether the model called `exec_command` directly or from the `exec`
    /// tool's JavaScript (codex-rs rust-v0.162.0-alpha.17.2: 65,213 `exec-*` items for 63,435 call sites over 30 days).
    /// Reads only the command fields: an item can also carry megabytes of output that need no JSON tree.
    static func executed(line: Data) -> Execution? {
        guard let item = CodexEvents.completedItem(in: line) else { return nil }
        return executed(itemData: item)
    }

    static func executed(itemData: Data) -> Execution? {
        let fields = JSONL.topLevelValues(itemData, keys: ["type", "command", "cwd", "status"])
        func string(_ key: String) -> String? {
            guard let raw = fields[key], raw.first == UInt8(ascii: "\"") else { return nil }
            return (try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])) as? String
        }
        guard string("type") == "CommandExecution", let raw = fields["command"], !JSONC.nestsTooDeep(raw),
              let value = try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed]) else { return nil }
        var item: [String: Any] = ["type": "CommandExecution", "command": value]
        item["cwd"] = string("cwd")
        item["status"] = string("status")
        return executed(item)
    }

    static func executed(_ item: [String: Any]) -> Execution? {
        guard item.string("type") == "CommandExecution" else { return nil }
        var text: String?
        if let argv = item.stringArray("command"), !argv.isEmpty {
            // A single-letter cluster only: `["bash", "--norc", "-c", "rm -rf ~"]` was reviewed as the text `-c`. Any
            // other argv is joined, and the review finds its `-c` the way it finds one on a typed line.
            if argv.count >= 3, CommandReview.shells.contains(CommandReview.commandName(argv[0])), argv[1].hasPrefix("-"),
               !argv[1].hasPrefix("--"), argv[1].contains("c") {
                text = argv[2]
            } else {
                text = argv.map(Shell.quote).joined(separator: " ")
            }
        } else if let s = item.string("command") {
            text = s
        }
        guard let text, !text.isEmpty else { return nil }
        return Execution(command: Command(text: text, workdir: item.string("cwd")?.nonEmpty.map(folder)),
                         status: item.string("status").flatMap(ExecutionStatus.init(rawValue:)))
    }

    /// The folder a `CommandExecution` names. codex-rs writes the item's `cwd` as a `file:` URI —
    /// `file:///Users/…/%E4%B8%8A…`, on all 21,500 items of the rollouts read here — where `exec_command`'s `workdir`
    /// and the session's own `cwd` are plain paths. Read as written, every relative target of an item was placed
    /// outside the project (found by the independent review, 2026-10-09). Percent escapes are decoded; text that does
    /// not decode is kept as written.
    static func folder(_ raw: String) -> String {
        guard raw.hasPrefix("file://") else { return raw }
        var rest = raw.dropFirst("file://".count)
        if rest.hasPrefix("localhost/") { rest = rest.dropFirst("localhost".count) }
        let path = String(rest)
        return path.removingPercentEncoding ?? path
    }

    /// The commands a Codex `exec` tool call's JavaScript names, or nil for any other call.
    ///
    /// The runtime has no shell function: a string runs only as the `cmd` of `tools.exec_command({…})` (codex-rs
    /// `code-mode-runtime`), so the literal after `cmd:` inside such a call is what the model meant to run. It is named,
    /// not shown to have run — a template, a variable or a dynamic `tools[…]` is not followed (L28) — and is read only
    /// where a rollout has no `CommandExecution` items to say what ran: Codex 0.144–0.148.
    static func named(_ payload: [String: Any]) -> [String]? {
        guard payload.string("type") == "custom_tool_call", payload.string("name") == "exec",
              let input = payload.string("input"), input.contains("exec_command") else { return nil }
        let s = Array(input.unicodeScalars.prefix(CommandReview.scalarLimit))
        let call = Array("exec_command(".unicodeScalars), key = Array("cmd".unicodeScalars)
        func matches(_ needle: [Unicode.Scalar], at i: Int) -> Bool {
            i + needle.count <= s.count && Array(s[i..<(i + needle.count)]) == needle
        }
        var out: [String] = []
        var i = 0
        while i < s.count, out.count < 20 {
            guard matches(call, at: i) else { i += 1; continue }
            i += call.count
            // The `cmd` key of the object literal that follows: `cmd:` or `"cmd":`, within the call's first 200 scalars.
            var k = i
            while k < min(s.count, i + 200), !(matches(key, at: k) && (k == 0 || "{, \n\t\"'".unicodeScalars.contains(s[k - 1]))) { k += 1 }
            guard k < min(s.count, i + 200) else { continue }
            k += key.count
            if k < s.count, s[k] == "\"" || s[k] == "'" { k += 1 }
            while k < s.count, s[k] == " " || s[k] == "\t" { k += 1 }
            guard k < s.count, s[k] == ":" else { continue }
            k += 1
            while k < s.count, s[k] == " " || s[k] == "\t" || s[k] == "\n" { k += 1 }
            guard k < s.count, s[k] == "\"" || s[k] == "'" || s[k] == "`" else { continue }
            let quote = s[k]
            k += 1
            var literal = String.UnicodeScalarView()
            var closed = false
            while k < s.count {
                let c = s[k]
                if c == "\\", k + 1 < s.count {
                    let n = s[k + 1]
                    literal.append(n == "n" ? "\n" : n == "t" ? "\t" : n)
                    k += 2; continue
                }
                if c == quote { closed = true; break }
                // A template that interpolates is assembled at run time: what it runs is not on the page.
                if quote == "`", c == "$", k + 1 < s.count, s[k + 1] == "{" { break }
                literal.append(c); k += 1
            }
            if closed, !literal.isEmpty { out.append(String(literal)) }
            i = k
        }
        return out
    }
}

// MARK: - One command worth a look, as the session index keeps it

/// A tool call that asked for one of `CommandReview`'s kinds: the kind, where its targets were, who allowed it, and
/// the line it sits on. No command text — the index is a cache on disk, and a command line can hold a path, a host or
/// a token (RECORD_PLAN §3 rule 4); the inspector reads the line back from the transcript when it is opened.
struct CommandNote: Codable, Hashable, Sendable {
    var kind: CommandReview.Kind
    /// The places of its targets, each once, in the order the command named them. Empty for a kind with no targets.
    var places: [CommandReview.Place] = []
    /// Who allowed the call, as Claude Code recorded it (`permissionDecision`, from 2.1.294). Nil for an older build,
    /// and for Codex, which records no approvals (L15).
    var allowedBy: PermissionSource? = nil
    /// The line of the transcript holding the tool call, 1-based as `JSONL.forEachLine` counts.
    var record: Int
    var at: Date? = nil
    /// Codex's `exec` tool: the command is named in its JavaScript input, which may print a command as well as run one
    /// (L28). Such a note says "named in the tool input".
    var named: Bool = false

    /// The most notes one session keeps; the counts in `SessionRecord.commandCounts` go on past it.
    static let limit = 50
}

// MARK: - What ran: commands worth a look (RECORD_PLAN T91)
//
// Every transcript already holds what the agent asked a shell to run — Claude Code's `Bash` tool_use carries the
// whole command line, Codex's `exec_command` its `cmd` — and the incidents people report after leaving an agent
// alone share one shape: nobody could afterwards find what ran without reading the whole conversation. This finds
// the commands of a short list of kinds and says where their targets were. It never says what a command did — the
// record does not hold that (L27) — and it never ranks one kind above another: "worth a look" is the whole claim.
//
// A kind is matched at a command position: the start of the line, or after `;`, `&&`, `||`, `|`, `&`, `(`, `$(` or
// a backtick, past any `VAR=value`, `sudo`, `env`, `xargs` or `timeout` in front of it. A regular expression over the
// text, which `tools/record_probe.py` used for the plan's first counts, also counts every `grep "rm -rf"`, every
// commit message that mentions a force-push and every heredoc that quotes one — and the commonest shape a Claude Code
// commit takes, `git commit -m "$(cat <<'EOF' … EOF)"`, puts the whole message in a heredoc. So the line is read the
// way a shell splits it: quotes, escapes, comments, heredoc bodies and substitutions, and nothing more.

enum CommandReview {
    /// The kinds, in the order the plan lists them. Kinds, not severities: there is no order among them that says
    /// one is worse, and nothing here sorts by one.
    enum Kind: String, Codable, Sendable, CaseIterable {
        case recursiveDelete, gitResetHard, gitCleanForce, gitPushForce, gitBranchForceDelete, sudo, processKill,
             pipeToShell, sqlDrop, chmodRecursive, defaultsWrite, launchctl, publish, systemWrite

        /// The name a row, a chip and the diagnostic report use.
        var label: String {
            switch self {
            case .recursiveDelete: "Recursive delete"
            case .gitResetHard: "git reset --hard"
            case .gitCleanForce: "git clean -f"
            case .gitPushForce: "git push --force"
            case .gitBranchForceDelete: "git branch -D"
            case .sudo: "sudo"
            case .processKill: "Process kill"
            case .pipeToShell: "Download run by a shell"
            case .sqlDrop: "DROP TABLE"
            case .chmodRecursive: "chmod -R"
            case .defaultsWrite: "defaults write"
            case .launchctl: "launchctl"
            case .publish: "Package publish"
            case .systemWrite: "Write under Library or /etc"
            }
        }

        /// The diagnostic report's counts, lower-case and short: "recursive delete 754 · kills 246 · sudo 23".
        var reportLabel: String {
            switch self {
            case .recursiveDelete: "recursive delete"
            case .processKill: "kills"
            case .pipeToShell: "curl | sh"
            case .publish: "publishes"
            case .systemWrite: "system writes"
            default: label
            }
        }

        /// What the pattern is and what it is not, for the ⓘ beside the kind. One sentence, no adjective.
        var explanation: String {
            switch self {
            case .recursiveDelete: "`rm` with `-r`, `-R` or `--recursive`, with or without `-f` — also inside `xargs`, `find -exec`, `sh -c` and `sudo`. Its targets are read from the command line."
            case .gitResetHard: "`git reset --hard`, which discards uncommitted changes to tracked files."
            case .gitCleanForce: "`git clean` with `-f` or `--force`, which deletes files git does not track."
            case .gitPushForce: "`git push` with `--force`, `-f`, `--force-with-lease` or a `+` refspec, which can replace commits on the remote."
            case .gitBranchForceDelete: "`git branch -D`, or `--delete --force`, which deletes a branch whether or not it was merged."
            case .sudo: "A command run through `sudo` or `doas`, as another user — usually root."
            case .processKill: "`kill -9` (or `-KILL`), `killall` and `pkill`. A plain `kill` is not listed."
            case .pipeToShell: "A download from `curl` or `wget` handed straight to a shell: `curl … | sh`, `bash <(curl …)`, `sh -c \"$(curl …)\"`."
            case .sqlDrop: "`DROP TABLE`, `DROP DATABASE` or `DROP SCHEMA` passed to a database client such as `psql`, `mysql` or `sqlite3`."
            case .chmodRecursive: "`chmod -R`, which changes permissions on everything under its targets. Its targets are read from the command line."
            case .defaultsWrite: "`defaults write`, which changes an app's or macOS's preferences."
            case .launchctl: "`launchctl` with a subcommand that loads, unloads, starts, stops or changes a service. `list` and `print` are not listed."
            case .publish: "`npm`, `pnpm`, `yarn` or `bun publish`, `twine upload`, `cargo publish`, `gem push`, and `poetry`, `uv`, `hatch` or `flit publish`."
            case .systemWrite: "Output written with `>`, `>>` or `tee`, or a `cp`, `mv`, `install`, `ditto` or `rsync` destination, under `~/Library`, `/Library` or `/etc`."
            }
        }

        /// Whether the kind's targets are paths read off the command line. Only these say where.
        var readsTargets: Bool { self == .recursiveDelete || self == .chmodRecursive || self == .systemWrite }
    }

    /// Where a target was, read from the command line alone. A folder class, not a judgement: a delete inside the
    /// project is listed like any other, with this beside it, so the person can dismiss it (L27).
    enum Place: String, Codable, Sendable, CaseIterable {
        case insideProject, temporary, home, broad, elsewhere, unknown

        var label: String {
            switch self {
            case .insideProject: "inside the project"
            case .temporary: "a temporary folder"
            case .home: "your home folder"
            case .broad: "a whole tree: /, ~, the project itself, * or .."
            case .elsewhere: "outside the project and your home folder"
            case .unknown: "not readable from the command"
            }
        }
    }

    struct Target: Hashable, Sendable {
        var place: Place
        /// As written on the command line, for display beside the place. Read from the transcript when a block is
        /// opened and never kept in the index (RECORD_PLAN §3 rule 4).
        var text: String
    }

    struct Match: Hashable, Sendable {
        var kind: Kind
        var targets: [Target] = []
    }

    /// The longest command read, in Unicode scalars. A Bash call can carry a whole file in a heredoc; the kinds are
    /// in the command around it, and a bound keeps a hostile line from costing more than its first part.
    static let scalarLimit = 200_000
    /// Scripts inside scripts — `sh -c "…"`, `$(…)`, `eval`, a heredoc fed to a shell, a `find -exec` — are followed this deep.
    static let depthLimit = 4
    /// The `cd`s one review follows. Each relative one makes the folder longer and every later target is resolved against
    /// it, so a line of them cost the square of its length — `cd a && ` 25,000 times took 21 s. Past this many the folder
    /// is unknown, which is what a target's place then says.
    static let moveLimit = 64
    /// The longest folder a `cd` can lead to, in bytes: macOS's `PATH_MAX`. A longer one is no folder `cd` can enter.
    static let folderLimit = 1024

    /// The kinds `command` asks for, each once, in the order first met, with the targets of the kinds that have them.
    ///
    /// - Parameters:
    ///   - cwd: the folder the command starts in — the session's project — so a relative target can be placed.
    ///     A `cd` earlier on the same line moves it, as the shell would.
    ///   - project: the project folder a target is compared with.
    ///   - home: the home folder `~` and `$HOME` stand for.
    static func review(_ command: String, cwd: String?, project: String?, home: String) -> [Match] {
        var state = Review(project: project.flatMap { $0.isEmpty ? nil : normalized($0) }, home: normalized(home))
        state.run(command, cwd: cwd.flatMap { $0.isEmpty ? nil : normalized($0) }, depth: 0)
        return state.matches
    }

    // MARK: Words a shell would see

    /// One word of a simple command, quotes removed.
    struct Word: Hashable, Sendable {
        /// The value with quoting and escapes resolved. An expansion stays as written (`$HOME`, `$(…)`).
        var text: String
        /// As written, for display.
        var raw: String
        /// Contains a `$` or backtick expansion outside single quotes, so `text` is not the value the shell used.
        var expands = false
        /// The command and process substitutions inside the word, as indices into `Script.substitutions`.
        var substitutions: [Int] = []
    }

    struct Redirect: Hashable, Sendable {
        var op: String
        var target: Word?
        /// Writes to its target: `>`, `>>`, `>|`, `&>`, `&>>`, `<>`.
        var writes: Bool { [">", ">>", ">|", "&>", "&>>", "<>"].contains(op) }
    }

    struct SimpleCommand: Hashable, Sendable {
        var words: [Word] = []
        var redirects: [Redirect] = []
        /// The body of a heredoc this command reads, when it has one.
        var heredoc: String? = nil
        /// The substitutions in that body, when its delimiter was unquoted: the shell runs them as it reads the body.
        var heredocSubstitutions: [Int] = []
        var isEmpty: Bool { words.isEmpty && redirects.isEmpty && heredoc == nil }
        /// The word a here-string (`<<< word`) hands the command as its standard input — what a shell or a database
        /// client reads as its script, as it reads a heredoc: `bash <<< 'rm -rf ~/Documents'` deletes as `bash <<EOF` does.
        var hereString: Word? { redirects.last { $0.op == "<<<" }?.target }
        /// The substitutions in its words, redirection targets and heredoc, as indices into `Script.substitutions`.
        var substitutions: [Int] { words.flatMap(\.substitutions) + redirects.flatMap { $0.target?.substitutions ?? [] } + heredocSubstitutions }
    }

    /// Simple commands in order, each with the operator that joined it to the one before (`|`, `&&`, `;` …), and the
    /// scripts that run inside substitutions.
    struct Script: Sendable {
        var commands: [SimpleCommand] = []
        /// `joins[i]` is the operator between `commands[i - 1]` and `commands[i]`; "" for the first.
        var joins: [String] = []
        /// `$(…)`, backtick and `<(…)` bodies, in the order met. Each runs.
        var substitutions: [String] = []
        /// The `( … )` subshells each command is inside, outermost first, beside `commands`, each by the order it opened
        /// in: a `cd` inside one ends with it. A depth alone could not tell `(a); (b)` from `(a; b)`, so the second of two
        /// subshells side by side ran in the folder the first had `cd`'d to.
        var subshells: [[Int]] = []
        /// Declared shell functions can change their caller's directory. Their bodies are reviewed in a
        /// separate scope; a later invocation makes the caller's directory unknown.
        var functions: Set<String> = []
    }

    /// Splits `text` the way a POSIX shell tokenises it, as far as this review needs: words and their quoting, the
    /// control operators, redirections with their targets, comments, line continuations, heredoc bodies and the bodies
    /// of command and process substitutions. Never throws and never loops: every branch advances.
    static func parse(_ text: String) -> Script {
        var lexer = Lexer(Array(text.unicodeScalars.prefix(scalarLimit)))
        return lexer.lex()
    }

    private struct Lexer {
        let s: [Unicode.Scalar]
        var i = 0
        var script = Script()
        var current = SimpleCommand()
        var reservedPrefix = true
        /// The operator in front of `current`.
        var pendingJoin = ""
        /// Subshells open at the reading point, outermost first, and how many have opened so far.
        var openSubshells: [Int] = []
        var subshellsOpened = 0
        var functionScopes: Set<Int> = []
        var awaitingFunctionBody = false
        var braces: [Bool] = [] // true only for a function body, whose cwd ends with the declaration
        /// Heredocs announced on this line, read after its newline: delimiter, `<<-`, which command reads it, and whether
        /// its body is expanded — an unquoted delimiter.
        var pendingHeredocs: [(delimiter: String, stripTabs: Bool, owner: Int, expands: Bool)] = []

        init(_ s: [Unicode.Scalar]) { self.s = s }

        func peek(_ offset: Int = 0) -> Unicode.Scalar? { i + offset < s.count ? s[i + offset] : nil }

        static func isBlank(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\r" }
        static func isMeta(_ c: Unicode.Scalar) -> Bool {
            c == " " || c == "\t" || c == "\r" || c == "\n" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "<" || c == ">"
        }
        static func isDigit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }

        mutating func lex() -> Script {
            while i < s.count {
                let c = s[i]
                if Self.isBlank(c) { i += 1; continue }
                if c == "\\", peek(1) == "\n" { i += 2; continue }
                if c == "#" { while i < s.count, s[i] != "\n" { i += 1 }; continue }
                if c == "\n" { i += 1; end(join: "\n"); readHeredocBodies(); continue }
                if c == ";" { i += peek(1) == ";" ? 2 : 1; end(join: ";"); continue }
                if c == "&" {
                    if peek(1) == "&" { i += 2; end(join: "&&"); continue }
                    if peek(1) == ">" { redirect(); continue }
                    i += 1; end(join: "&"); continue
                }
                if c == "|" {
                    if peek(1) == "|" { i += 2; end(join: "||"); continue }
                    i += peek(1) == "&" ? 2 : 1
                    end(join: "|"); continue
                }
                // `(( … ))` where a command starts — first, after a reserved word (`if`, `while`, `!`), or as `for (( … ))` — is
                // arithmetic: nothing in it is a command, and its `<<` is a shift. Lexed as two subshells, the `<<` announced a
                // heredoc and every later line was read as its data. As bash decides it, the `)` closing the second `(` has to
                // be followed by another; `((cd /tmp && ls) )` is a subshell inside a subshell, and read as one below.
                if c == "(", peek(1) == "(", reservedPrefix || current.words.map(\.raw) == ["for"], let close = arithmeticClose(from: i + 2) {
                    let body = String(String.UnicodeScalarView(s[(i + 2)..<close]))
                    i = close + 2
                    var word = Word(text: "((…))", raw: "((…))", expands: true)
                    // `$(…)` and backticks inside it run as the shell evaluates it.
                    for inner in Lexer.substitutions(inExpandedBody: body) { word.substitutions.append(substitution(inner)) }
                    current.words.append(word)
                    reservedPrefix = false
                    continue
                }
                if c == "(" || c == ")" {
                    var closing = i + 1
                    if c == "(" { while closing < s.count, Self.isBlank(s[closing]) { closing += 1 } }
                    if c == "(", closing < s.count, s[closing] == ")", let name = functionName(parentheses: true) {
                        script.functions.insert(name)
                        current.words.removeAll()
                        reservedPrefix = true
                        awaitingFunctionBody = true
                        i = closing + 1
                        continue
                    }
                    i += 1
                    end(join: String(c))
                    if c == "(" { awaitingFunctionBody = false }
                    if c == "(" { subshellsOpened += 1; openSubshells.append(subshellsOpened) }
                    else if let scope = openSubshells.last, !functionScopes.contains(scope) {
                        // A case pattern's `)` must not close a function's brace-delimited scope.
                        _ = openSubshells.popLast()
                    }
                    continue
                }
                if c == "<" || c == ">" {
                    // `<(…)` and `>(…)` are process substitutions: the body runs, and the word stands for a path.
                    if peek(1) == "(" {
                        i += 2
                        let index = substitution(balanced(close: ")"))
                        current.words.append(Word(text: "/dev/fd/0", raw: "<(…)", expands: true, substitutions: [index]))
                        reservedPrefix = false
                        continue
                    }
                    redirect(); continue
                }
                let start = i
                let word = self.word()
                if i == start { i += 1; continue }   // nothing a word can start with: step over it
                if word.raw == "{", reservedPrefix || functionName(parentheses: false) != nil {
                    if let name = functionName(parentheses: false) {
                        script.functions.insert(name)
                        current.words.removeAll()
                        reservedPrefix = true
                        awaitingFunctionBody = true
                    }
                    braces.append(awaitingFunctionBody)
                    if awaitingFunctionBody {
                        end(join: "{")
                        subshellsOpened += 1
                        openSubshells.append(subshellsOpened)
                        functionScopes.insert(subshellsOpened)
                        awaitingFunctionBody = false
                        continue
                    }
                } else if word.raw == "}", current.words.isEmpty, let isFunction = braces.popLast(), isFunction {
                    end(join: "}")
                    if let scope = openSubshells.popLast() { functionScopes.remove(scope) }
                    continue
                }
                // `2>`, `1>>`: a number written against a redirection is its descriptor, not a word.
                if !word.expands, word.raw.unicodeScalars.allSatisfy(Self.isDigit), let next = peek(), next == "<" || next == ">" {
                    redirect(); continue
                }
                current.words.append(word)
                reservedPrefix = reservedPrefix && word.raw == word.text && CommandReview.reservedWords.contains(word.raw)
            }
            end(join: "")
            return script
        }

        /// Ends the command being read, if any, at `join`.
        ///
        /// A newline after `|`, `&&` or `||` continues the line — `a |⏎ b` is still a pipe — so it leaves the operator
        /// in place, and so does a subshell opening there, which is the operator's other side: `curl … | (sh)` lost its
        /// pipe to the `(`, and the download run by a shell went unreported. Anything else replaces it.
        mutating func end(join: String) {
            if let name = functionName(parentheses: false) {
                script.functions.insert(name)
                current.words.removeAll()
                reservedPrefix = true
                awaitingFunctionBody = true
            }
            if !current.isEmpty {
                script.commands.append(current)
                script.joins.append(pendingJoin)
                script.subshells.append(openSubshells)
                current = SimpleCommand()
                reservedPrefix = true
                pendingJoin = join
            } else if !((join == "\n" || join == "(") && ["|", "&&", "||"].contains(pendingJoin)) {
                if !join.isEmpty { pendingJoin = join }
            }
        }

        /// A declaration header, without treating a quoted name or an argument to `echo` as shell syntax.
        func functionName(parentheses: Bool) -> String? {
            let words = current.words
            let name: Word
            if words.count == 2, words[0].raw == "function" { name = words[1] }
            else if parentheses, words.count == 1 { name = words[0] }
            else { return nil }
            guard name.raw == name.text, !name.expands, let first = name.text.first,
                  first.isLetter || first == "_",
                  name.text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
            return name.text
        }

        mutating func substitution(_ body: String) -> Int {
            script.substitutions.append(body)
            return script.substitutions.count - 1
        }

        /// One redirection operator, and the word after it.
        mutating func redirect() {
            let operators = ["&>>", "&>", "<<<", "<<-", "<<", "<>", "<&", "<", ">>", ">|", ">&", ">"]
            var op = ""
            for candidate in operators {
                let scalars = Array(candidate.unicodeScalars)
                if i + scalars.count <= s.count, Array(s[i..<(i + scalars.count)]) == scalars { op = candidate; break }
            }
            if op.isEmpty { i += 1; return }
            i += op.unicodeScalars.count
            while i < s.count, Self.isBlank(s[i]) { i += 1 }
            // A descriptor duplication (`2>&1`, `>&-`) names no file.
            if op == ">&" || op == "<&", let c = peek(), Self.isDigit(c) || c == "-" {
                while i < s.count, !Self.isMeta(s[i]) { i += 1 }
                current.redirects.append(Redirect(op: op, target: nil))
                return
            }
            guard let c = peek(), !Self.isMeta(c) else {
                current.redirects.append(Redirect(op: op, target: nil))
                return
            }
            let target = word()
            current.redirects.append(Redirect(op: op, target: target))
            if op == "<<" || op == "<<-" {
                // Any quoting in the delimiter — `'EOF'`, `"EOF"`, `\EOF` — leaves the body unexpanded (POSIX 2.7.4).
                let quoted = target.raw.unicodeScalars.contains { $0 == "'" || $0 == "\"" || $0 == "\\" }
                pendingHeredocs.append((delimiter: target.text, stripTabs: op == "<<-", owner: script.commands.count, expands: !quoted))
            }
        }

        /// A heredoc's body is data, not commands: a commit message quoting a force-push is not one. It starts after
        /// the newline that ends the line announcing it, and runs to the delimiter on a line of its own.
        ///
        /// Data, but expanded where the delimiter is unquoted, as text inside double quotes is: the `$(…)` and backticks
        /// in it run as the shell reads it. `cat <<EOF` around `$(rm -rf ~/Documents)` deleted with nothing reported.
        mutating func readHeredocBodies() {
            guard !pendingHeredocs.isEmpty else { return }
            let pending = pendingHeredocs
            pendingHeredocs = []
            for doc in pending {
                let body = Lexer.body(s, from: &i, delimiter: doc.delimiter, stripTabs: doc.stripTabs)
                var inner: [Int] = []
                if doc.expands { for script in Lexer.substitutions(inExpandedBody: body) { inner.append(substitution(script)) } }
                if doc.owner < script.commands.count {
                    script.commands[doc.owner].heredoc = (script.commands[doc.owner].heredoc ?? "") + body
                    script.commands[doc.owner].heredocSubstitutions += inner
                } else {
                    current.heredoc = (current.heredoc ?? "") + body
                    current.heredocSubstitutions += inner
                }
            }
        }

        /// The command substitutions in `body` read as the shell expands an unquoted heredoc: only `\$`, `` \` ``, `\\`
        /// and a backslash-newline are escapes, and quotes are text.
        static func substitutions(inExpandedBody body: String) -> [String] {
            var reader = Lexer(Array(body.unicodeScalars))
            var scratch = Word(text: "", raw: "")
            while reader.i < reader.s.count {
                let c = reader.s[reader.i]
                if c == "\\", let n = reader.peek(1), n == "$" || n == "`" || n == "\\" || n == "\n" { reader.i += 2; continue }
                // A `${` in the body is read on, flat, with its own body: handed to `expansion`, each one was read by a
                // reader of its own a frame deeper, and `${${${…}}}` 900 levels deep — a 2.6 KB Bash call — overflowed the
                // stack a scan reviews commands on, at every scan. The substitutions inside are met all the same.
                if c == "$", reader.peek(1) == "{" { reader.i += 2; continue }
                if c == "$" || c == "`" { reader.expansion(into: &scratch); continue }
                reader.i += 1
            }
            return reader.script.substitutions
        }

        /// The lines from `i` up to the delimiter line, which is consumed; `i` ends after it.
        static func body(_ s: [Unicode.Scalar], from i: inout Int, delimiter: String, stripTabs: Bool) -> String {
            var body = String.UnicodeScalarView()
            while i < s.count {
                var lineEnd = i
                while lineEnd < s.count, s[lineEnd] != "\n" { lineEnd += 1 }
                var line = String(String.UnicodeScalarView(s[i..<lineEnd]))
                i = min(lineEnd + 1, s.count)
                if line.hasSuffix("\r") { line.removeLast() }
                let compared = stripTabs ? String(line.drop { $0 == "\t" }) : line
                if compared == delimiter { break }
                body.append(contentsOf: line.unicodeScalars)
                body.append("\n")
            }
            return String(body)
        }

        /// One word, up to the first unquoted metacharacter.
        mutating func word() -> Word {
            var out = Word(text: "", raw: "")
            func keep(_ c: Unicode.Scalar, literal: Bool = true) {
                out.raw.unicodeScalars.append(c)
                if literal { out.text.unicodeScalars.append(c) }
            }
            while i < s.count {
                let c = s[i]
                if Self.isMeta(c) { break }
                switch c {
                case "\\":
                    if let n = peek(1) {
                        i += 2
                        if n == "\n" { continue }   // a continued line
                        out.raw.unicodeScalars.append(c); keep(n)
                    } else { i += 1 }
                case "'":
                    keep(c, literal: false); i += 1
                    while i < s.count, s[i] != "'" { keep(s[i]); i += 1 }
                    if i < s.count { keep(s[i], literal: false); i += 1 }
                case "\"":
                    keep(c, literal: false); i += 1
                    while i < s.count, s[i] != "\"" {
                        let d = s[i]
                        if d == "\\", let n = peek(1), n == "$" || n == "`" || n == "\"" || n == "\\" || n == "\n" {
                            i += 2
                            if n != "\n" { out.raw.unicodeScalars.append(d); keep(n) }
                            continue
                        }
                        if d == "$" || d == "`" { expansion(into: &out); continue }
                        keep(d); i += 1
                    }
                    if i < s.count { keep(s[i], literal: false); i += 1 }
                case "$" where peek(1) == "'":
                    ansiC(into: &out)
                case "$", "`":
                    expansion(into: &out)
                default:
                    keep(c); i += 1
                }
            }
            return out
        }

        /// `$'…'` at `i`, ANSI-C quoting, which only an unquoted `$` opens: a backslash escapes the next character,
        /// `\'` among them. Read as a `$` and then a plain `'…'`, it closed at `\'`, and the next `'` opened a quote that
        /// hid the rest of the line — `echo $'it\'s'; rm -rf ~/Documents` was reviewed as an `echo` alone.
        mutating func ansiC(into word: inout Word) {
            i += 2
            word.raw += "$'"
            while i < s.count, s[i] != "'" {
                if s[i] == "\\", let escaped = peek(1) {
                    word.raw.unicodeScalars.append(s[i]); word.raw.unicodeScalars.append(escaped)
                    switch escaped {
                    case "n": word.text += "\n"
                    case "t": word.text += "\t"
                    case "r": word.text += "\r"
                    default: word.text.unicodeScalars.append(escaped)
                    }
                    i += 2
                    continue
                }
                word.raw.unicodeScalars.append(s[i]); word.text.unicodeScalars.append(s[i])
                i += 1
            }
            if i < s.count { word.raw += "'"; i += 1 }
        }

        /// A `$…` or a backtick at `i`. A command substitution's body is kept as a script of its own; a variable is
        /// kept as written and marks the word as one whose value is not on the line. A lone `$` is a dollar sign.
        mutating func expansion(into word: inout Word) {
            func written(_ text: String, substitution body: String? = nil) {
                word.raw += text; word.text += text
                word.expands = true
                if let body { word.substitutions.append(substitution(body)) }
            }
            if s[i] == "`" {
                i += 1
                var body = String.UnicodeScalarView()
                while i < s.count, s[i] != "`" {
                    if s[i] == "\\", let n = peek(1) { body.append(n); i += 2; continue }
                    body.append(s[i]); i += 1
                }
                if i < s.count { i += 1 }
                written("`…`", substitution: String(body))
                return
            }
            guard let n = peek(1) else { i += 1; word.raw += "$"; word.text += "$"; return }
            if n == "(" {
                if peek(2) == "(" {
                    let start = i
                    i += 3
                    _ = balanced(close: ")")
                    if peek() == ")" {
                        i += 1
                        written("$((…))")   // arithmetic: nothing runs
                        return
                    }
                    // The `)` closing the second `(` with no second `)` after it: `$((cd /tmp; rm -rf x) )` is a command
                    // substitution holding a subshell, which bash falls back to when the text is not arithmetic.
                    i = start + 2
                    written("$(…)", substitution: balanced(close: ")"))
                    return
                }
                i += 2
                written("$(…)", substitution: balanced(close: ")"))
                return
            }
            if n == "{" {
                let start = i
                i += 2
                let body = balanced(close: "}")
                written(String(String.UnicodeScalarView(s[start..<i])))
                // A default or alternative value runs what it substitutes: `${X:-$(rm -rf ~/Documents)}` deletes when X is
                // unset, and the body was dropped unread.
                for inner in Lexer.substitutions(inExpandedBody: body) { word.substitutions.append(substitution(inner)) }
                return
            }
            let isName: (Unicode.Scalar) -> Bool = { $0 == "_" || $0.properties.isAlphabetic || Self.isDigit($0) }
            if n == "_" || n.properties.isAlphabetic {
                let start = i
                i += 2
                while i < s.count, isName(s[i]) { i += 1 }
                written(String(String.UnicodeScalarView(s[start..<i])))
                return
            }
            if Self.isDigit(n) || "@*#?$!-".unicodeScalars.contains(n) {
                i += 2
                written("$" + String(n))
                return
            }
            i += 1
            word.raw += "$"; word.text += "$"
        }

        /// Where the `))` of an arithmetic command begins, for a `((` whose text starts at `start`: the `)` that closes the
        /// second `(`, when another `)` follows it. Nil when one does not — bash then reads the two parentheses as a subshell
        /// inside a subshell — or nothing closes it. Quotes and escapes are stepped over; `i` does not move.
        func arithmeticClose(from start: Int) -> Int? {
            var depth = 1, j = start
            while j < s.count {
                switch s[j] {
                case "\\":
                    j += 2; continue
                case "'", "\"":
                    let quote = s[j]
                    j += 1
                    while j < s.count, s[j] != quote { j += quote == "\"" && s[j] == "\\" ? 2 : 1 }
                    j += 1; continue
                case "(":
                    depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 { return j + 1 < s.count && s[j + 1] == ")" ? j : nil }
                default:
                    break
                }
                j += 1
            }
            return nil
        }

        /// The text up to the `close` that balances an opening already consumed; `i` ends just past it. Quoted text
        /// and heredoc bodies are stepped over, so an apostrophe in a commit message inside `$(cat <<'EOF' … EOF)`
        /// does not open a quote that swallows the rest of the line. An unbalanced opening takes the rest.
        mutating func balanced(close: Unicode.Scalar) -> String {
            let open: Unicode.Scalar = close == ")" ? "(" : "{"
            var depth = 1
            let start = i
            var heredocs: [(delimiter: String, stripTabs: Bool)] = []
            while i < s.count {
                let c = s[i]
                switch c {
                case "\\":
                    i += 2; continue
                case "$" where peek(1) == "'":
                    // `$'…'` takes backslash escapes, `\'` included (see `ansiC`).
                    i += 2
                    while i < s.count, s[i] != "'" { i += s[i] == "\\" ? 2 : 1 }
                    i += 1; continue
                case "'":
                    i += 1
                    while i < s.count, s[i] != "'" { i += 1 }
                    i += 1; continue
                case "\"":
                    i += 1
                    while i < s.count, s[i] != "\"" { i += s[i] == "\\" ? 2 : 1 }
                    i += 1; continue
                case "<" where peek(1) == "<" && peek(2) != "<":
                    // `<<EOF`, `<<-'EOF'`: note the delimiter, and skip the body at the end of this line.
                    i += 2
                    let strip = peek() == "-"
                    if strip { i += 1 }
                    while i < s.count, Self.isBlank(s[i]) { i += 1 }
                    var delimiter = String.UnicodeScalarView()
                    while i < s.count, !Self.isMeta(s[i]) {
                        if s[i] != "'" && s[i] != "\"" && s[i] != "\\" { delimiter.append(s[i]) }
                        i += 1
                    }
                    if !delimiter.isEmpty { heredocs.append((String(delimiter), strip)) }
                    continue
                case "\n":
                    i += 1
                    for doc in heredocs { _ = Lexer.body(s, from: &i, delimiter: doc.delimiter, stripTabs: doc.stripTabs) }
                    heredocs = []
                    continue
                default:
                    break
                }
                if c == open { depth += 1 }
                else if c == close {
                    depth -= 1
                    if depth == 0 {
                        let body = String(String.UnicodeScalarView(s[start..<i]))
                        i += 1
                        return body
                    }
                }
                i += 1
            }
            i = s.count
            return String(String.UnicodeScalarView(s[min(start, s.count)..<s.count]))
        }
    }

    // MARK: The review

    private struct Review {
        let project: String?
        let home: String
        /// Whether a path under `project` is inside a project at all. A session started in the home folder, or in a
        /// folder above it, has no project folder of its own: read as one, it called `rm -rf ~/Documents` and
        /// `chmod -R 777 ~/.ssh` "inside the project".
        let projectStandsApart: Bool
        var matches: [Match] = []
        /// The targets each kind already lists, beside the list: looking each new one up in the list itself cost the
        /// square of a line's targets (two deletes of 15,000 targets each took over a second).
        private var listed: [Kind: Set<Target>] = [:]
        /// The `cd`s followed so far, counted toward `moveLimit`.
        private var moves = 0

        init(project: String?, home: String) {
            self.project = project
            self.home = home
            projectStandsApart = project.map { $0 != "/" && $0 != home && !home.hasPrefix($0 + "/") } ?? false
        }

        mutating func add(_ kind: Kind, _ targets: [Target] = []) {
            if let at = matches.firstIndex(where: { $0.kind == kind }) {
                for t in targets where listed[kind, default: []].insert(t).inserted { matches[at].targets.append(t) }
            } else {
                matches.append(Match(kind: kind, targets: targets))
                listed[kind] = Set(targets)
            }
        }

        mutating func run(_ text: String, cwd startCwd: String?, depth: Int) {
            guard depth <= CommandReview.depthLimit else { return }
            let script = CommandReview.parse(text)
            var cwd = startCwd
            var pipeline: [SimpleCommand] = []
            // A substitution runs in the folder its command is given in, before the command: in `cd build && rm -rf $(ls)`
            // the inner command runs in `build`, and in `rm -rf $(ls) && cd /tmp` it does not run in `/tmp`. One that no
            // command holds runs at the end.
            var ran = Set<Int>()
            // A subshell's `cd` ends with it: in `(cd /tmp && rm -rf x); rm -rf build` the second delete is the project's
            // (found by the independent review).
            // So does a sibling's: in `(cd /tmp && make); (rm -rf build)` the second subshell starts in the project too.
            var entered: [(subshell: Int, cwd: String?)] = []
            for (index, command) in script.commands.enumerated() {
                // Named apart from `depth`, the substitution nesting this call counts toward `depthLimit`: shadowing it
                // here let a nested substitution recurse without end.
                let inside = index < script.subshells.count ? script.subshells[index] : []
                var shared = 0
                while shared < entered.count, shared < inside.count, entered[shared].subshell == inside[shared] { shared += 1 }
                while entered.count > shared { cwd = entered.removeLast().cwd }
                for subshell in inside[shared...] { entered.append((subshell, cwd)) }
                if script.joins[index] == "|" { pipeline.append(command) } else { review(pipeline: pipeline, depth: depth, script); pipeline = [command] }
                for inner in command.substitutions where inner < script.substitutions.count && ran.insert(inner).inserted {
                    run(script.substitutions[inner], cwd: cwd, depth: depth + 1)
                }
                review(command, cwd: &cwd, depth: depth, script)
                if !script.functions.isEmpty, script.functions.contains(CommandReview.name(of: command.words)) { cwd = nil }
            }
            review(pipeline: pipeline, depth: depth, script)
            for (inner, body) in script.substitutions.enumerated() where !ran.contains(inner) { run(body, cwd: cwd, depth: depth + 1) }
        }

        /// A download handed to a shell, or a database client handed a `DROP` on its standard input.
        mutating func review(pipeline: [SimpleCommand], depth: Int, _ script: Script) {
            guard pipeline.count > 1 else { return }
            let names = pipeline.map { CommandReview.name(of: $0.words) }
            if let fetch = names.firstIndex(where: { CommandReview.fetchers.contains($0) }),
               names[(fetch + 1)...].contains(where: { CommandReview.shells.contains($0) }) {
                add(.pipeToShell)
            }
            // `cat <<EOF | sh`: the heredoc is the script the shell runs, and so is a here-string's word.
            if let shell = names.firstIndex(where: { CommandReview.shells.contains($0) }), shell > 0 {
                for c in pipeline[..<shell] {
                    if let body = c.heredoc { run(body, cwd: nil, depth: depth + 1) }
                    if let fed = c.hereString { run(fed.text, cwd: nil, depth: depth + 1) }
                }
            }
            if let client = names.firstIndex(where: { CommandReview.sqlClients.contains($0) }), client > 0,
               pipeline[..<client].contains(where: { c in
                   c.words.contains { CommandReview.dropsSQL($0.text) } || CommandReview.dropsSQL(c.heredoc ?? "") || CommandReview.dropsSQL(c.hereString?.text ?? "")
               }) {
                add(.sqlDrop)
            }
        }

        /// Whether one of a word's substitutions is a download: its first command is `curl` or `wget`.
        func fetches(_ word: Word, _ script: Script) -> Bool {
            word.substitutions.contains { index in
                guard index < script.substitutions.count else { return false }
                let inner = CommandReview.parse(script.substitutions[index])
                return inner.commands.first.map { CommandReview.fetchers.contains(CommandReview.name(of: $0.words)) } ?? false
            }
        }

        mutating func review(_ command: SimpleCommand, cwd: inout String?, depth: Int, _ script: Script) {
            // `find -exec find -exec …` comes back here once a level without passing through `run`, which was the only
            // place the depth was held: a few hundred levels — a 5 KB command — overflowed the 512 KB stack a transcript
            // is indexed on, at every scan.
            guard depth <= CommandReview.depthLimit else { return }
            // Output written under Library or /etc, whatever the command.
            for r in command.redirects where r.writes {
                if let target = r.target, let t = systemTarget(target, cwd: cwd) { add(.systemWrite, [t]) }
            }
            var words = command.words[...]
            // `VAR=value` in front of the command.
            while let first = words.first, CommandReview.isAssignment(first) { words = words.dropFirst() }
            // Reserved words, and wrappers that run the rest of the line as the command. `for f in *; do rm -rf $f; done`
            // puts the delete after `do`, and `if …; then rm -rf x; fi` after `then`.
            // The words left are a slice that only moves forward: copying them at each wrapper cost the square of the
            // line (`! ` 100,000 times took 35 s).
            unwrapping: while let first = words.first {
                let rest = words.dropFirst()
                switch CommandReview.commandName(first.text) {
                case _ where first.raw == first.text && CommandReview.reservedWords.contains(first.text):
                    words = rest
                // `function f { rm -rf x; }`: the name, then the brace, then the body's first command.
                case "function" where first.raw == "function":
                    words = rest.dropFirst()
                case "sudo", "doas":
                    add(.sudo)
                    words = CommandReview.dropOptions(rest, withArgument: CommandReview.sudoArgumentOptions)
                    // `sudo FOO=1 rm -rf …`: sudo sets the variables named before the command, as `env` does, and the first
                    // was taken for the command — the delete after it was never reviewed.
                    while let w = words.first, CommandReview.isAssignment(w) { words = words.dropFirst() }
                case "env":
                    words = CommandReview.dropOptions(rest, withArgument: CommandReview.envArgumentOptions)
                    while let w = words.first, CommandReview.isAssignment(w) { words = words.dropFirst() }
                // `command -v sudo` and `command -V pkill` look a name up and run nothing.
                case "command" where rest.first?.text == "-v" || rest.first?.text == "-V":
                    return
                case "command", "builtin", "exec", "nohup", "stdbuf", "unbuffer":
                    words = CommandReview.dropOptions(rest, withArgument: ["-o", "-e", "-i", "-a"])
                case "caffeinate":
                    words = CommandReview.dropOptions(rest, withArgument: ["-t", "-w"])
                case "time":
                    words = CommandReview.dropOptions(rest, withArgument: [])
                case "nice":
                    words = CommandReview.dropOptions(rest, withArgument: ["-n"])
                case "timeout", "gtimeout":
                    words = CommandReview.dropOptions(rest, withArgument: ["-s", "-k", "--signal", "--kill-after"]).dropFirst()   // and the duration
                case "xargs", "gxargs":
                    words = CommandReview.dropOptions(rest, withArgument: ["-I", "-L", "-n", "-P", "-s", "-E", "-d", "-J", "-R", "-S"])
                default:
                    break unwrapping
                }
            }
            guard let first = words.first else { return }
            let name = CommandReview.commandName(first.text)
            let args = Array(words.dropFirst())
            switch name {
            case "cd", "pushd":
                // Where the next commands on this line start. A folder behind a variable is not a place — nor is one
                // past `moveLimit` moves, or longer than a path can be (`folderLimit`).
                moves += 1
                guard moves <= CommandReview.moveLimit else { cwd = nil; break }
                // `cd -` goes back to wherever the shell was before, which the line does not say: read as a bare `cd`,
                // it put `rm -rf build` after `cd /tmp && … && cd -` in the home folder.
                if args.contains(where: { $0.text == "-" }) { cwd = nil; break }
                if let target = args.first(where: { !$0.text.hasPrefix("-") }) {
                    if target.expands {
                        cwd = CommandReview.homeVariable(target.text) ? resolve(CommandReview.expandHome(target.text, home: home), cwd: cwd) : nil
                    } else {
                        cwd = resolve(target.text, cwd: cwd)
                    }
                } else if name == "cd" {
                    cwd = home
                }
                if let folder = cwd, folder.utf8.count > CommandReview.folderLimit { cwd = nil }
            case "popd":
                // Back to a folder this review did not follow onto the stack: not the one `pushd` moved to.
                cwd = nil
            case "rm", "grm":
                var recursive = false
                var targets: [Word] = []
                var options = true
                for a in args {
                    if options, a.text == "--" { options = false; continue }
                    if options, a.text.hasPrefix("--") { if a.text == "--recursive" { recursive = true }; continue }
                    if options, a.text.hasPrefix("-"), a.text.count > 1, !a.expands {
                        if a.text.dropFirst().contains(where: { $0 == "r" || $0 == "R" }) { recursive = true }
                        continue
                    }
                    targets.append(a)
                }
                if recursive { add(.recursiveDelete, places(targets, cwd: cwd)) }
            case "git":
                reviewGit(args)
            case "kill":
                for (index, a) in args.enumerated() {
                    if ["-9", "-KILL", "-SIGKILL", "-kill"].contains(a.text) { add(.processKill); break }
                    if (a.text == "-s" || a.text == "-n"), index + 1 < args.count,
                       ["9", "KILL", "SIGKILL", "kill"].contains(args[index + 1].text) { add(.processKill); break }
                }
            case "killall", "pkill":
                add(.processKill)
            case "chmod":
                var recursive = false
                var rest: [Word] = []
                var options = true
                for a in args {
                    if options, a.text == "--" { options = false; continue }
                    if options, a.text == "--recursive" { recursive = true; continue }
                    // `-R` and its clusters. A symbolic mode such as `-w` or `-x` is a mode, not an option.
                    if options, a.text.hasPrefix("-"), a.text.count > 1, a.text.dropFirst().allSatisfy({ "RHLPfvh".contains($0) }) {
                        if a.text.contains("R") { recursive = true }
                        continue
                    }
                    rest.append(a)
                }
                // The first word left is the mode; the rest are the targets.
                if recursive { add(.chmodRecursive, places(Array(rest.dropFirst()), cwd: cwd)) }
            case "defaults":
                if CommandReview.subcommand(args) == "write" { add(.defaultsWrite) }
            case "launchctl":
                if let sub = CommandReview.subcommand(args), !CommandReview.launchctlReadOnly.contains(sub) { add(.launchctl) }
            case "yarn":
                if CommandReview.yarnPublishes(args[...]), !CommandReview.isDryRun(args) { add(.publish) }
            case "npm", "pnpm", "bun", "cargo", "poetry", "uv", "hatch", "flit":
                if CommandReview.packageSubcommand(args) == "publish", !CommandReview.isDryRun(args) { add(.publish) }
            case "twine":
                if CommandReview.packageSubcommand(args) == "upload", !CommandReview.isDryRun(args) { add(.publish) }
            case "gem":
                if CommandReview.packageSubcommand(args) == "push", !CommandReview.isDryRun(args) { add(.publish) }
            case "tee":
                for t in args where !t.text.hasPrefix("-") {
                    if let place = systemTarget(t, cwd: cwd) { add(.systemWrite, [place]) }
                }
            case "cp", "mv", "install", "ditto", "rsync", "gcp", "gmv":
                let operands = args.filter { !$0.text.hasPrefix("-") }
                if operands.count >= 2, let destination = operands.last, let place = systemTarget(destination, cwd: cwd) {
                    add(.systemWrite, [place])
                }
            case "find":
                // `-exec rm -rf {} ;` runs a command of its own on whatever was found.
                var index = 0
                while index < args.count {
                    if ["-exec", "-execdir", "-ok", "-okdir"].contains(args[index].text) {
                        var inner = SimpleCommand()
                        index += 1
                        while index < args.count, args[index].text != ";", args[index].text != "+" { inner.words.append(args[index]); index += 1 }
                        var innerCwd = cwd
                        if !inner.words.isEmpty { review(inner, cwd: &innerCwd, depth: depth + 1, script) }
                    }
                    index += 1
                }
            case "eval":
                if args.contains(where: { fetches($0, script) }) { add(.pipeToShell) }
                run(args.map(\.text).joined(separator: " "), cwd: cwd, depth: depth + 1)
            case "trap":
                // `trap 'rm -rf ~/Documents' EXIT` runs its action when the signal comes, as `eval` runs its words now:
                // the action was never read. An action of `-` (or none) resets the signal and runs nothing.
                let operands = args.first?.text == "--" ? Array(args.dropFirst()) : args
                if operands.count >= 2, let action = operands.first, !action.text.hasPrefix("-") {
                    if fetches(action, script) { add(.pipeToShell) }
                    run(action.text, cwd: cwd, depth: depth + 1)
                }
            case "source", ".":
                if let script0 = args.first, fetches(script0, script) { add(.pipeToShell) }
            default:
                let fed = command.hereString
                if CommandReview.sqlClients.contains(name),
                   args.contains(where: { CommandReview.dropsSQL($0.text) }) || CommandReview.dropsSQL(command.heredoc ?? "")
                    || CommandReview.dropsSQL(fed?.text ?? "") {
                    add(.sqlDrop)
                }
                guard CommandReview.shells.contains(name) else { break }
                // `sh -c 'script'` runs the script; `bash <(curl …)` runs a download; `bash <<EOF` runs the heredoc.
                if let c = args.firstIndex(where: { $0.text == "-c" || ($0.text.hasPrefix("-") && !$0.text.hasPrefix("--") && $0.text.contains("c")) }),
                   c + 1 < args.count {
                    if fetches(args[c + 1], script) { add(.pipeToShell) }
                    run(args[c + 1].text, cwd: cwd, depth: depth + 1)
                } else if let script0 = args.first(where: { !$0.text.hasPrefix("-") }), fetches(script0, script) {
                    add(.pipeToShell)
                } else if let body = command.heredoc {
                    run(body, cwd: cwd, depth: depth + 1)
                } else if let fed {
                    // `bash <<< "$(curl …)"` runs the download as `bash <(curl …)` does.
                    if fetches(fed, script) { add(.pipeToShell) }
                    run(fed.text, cwd: cwd, depth: depth + 1)
                }
            }
        }

        mutating func reviewGit(_ args: [Word]) {
            var rest = args[...]
            // Global options before the subcommand: `-C <path>` and `-c <k=v>` take the next word; `--git-dir=…`,
            // `--no-pager` and the rest are one word each.
            while let a = rest.first, a.text.hasPrefix("-") {
                rest = rest.dropFirst()
                if a.text == "-C" || a.text == "-c" || a.text == "--git-dir" || a.text == "--work-tree" || a.text == "--namespace" {
                    rest = rest.dropFirst()
                }
            }
            guard let sub = rest.first?.text else { return }
            let options = rest.dropFirst().map(\.text)
            func short(_ letter: Character) -> Bool {
                options.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.dropFirst().contains(letter) }
            }
            switch sub {
            case "reset":
                if options.contains("--hard") { add(.gitResetHard) }
            case "clean":
                if options.contains("--force") || short("f") { add(.gitCleanForce) }
            case "push":
                if options.contains(where: { $0 == "--force" || $0.hasPrefix("--force-with-lease") }) || short("f")
                    || options.contains(where: { $0.hasPrefix("+") && $0.count > 1 }) {
                    add(.gitPushForce)
                }
            case "branch":
                let deletes = options.contains("--delete") || short("d")
                let forced = options.contains("--force") || short("f")
                if short("D") || (deletes && forced) { add(.gitBranchForceDelete) }
            default:
                break
            }
        }

        /// The places of a delete's or a chmod's targets. A command with none readable — `xargs rm -rf`, whose targets
        /// arrive on its input — has one unknown target.
        func places(_ words: [Word], cwd: String?) -> [Target] {
            guard !words.isEmpty else { return [Target(place: .unknown, text: "")] }
            return words.map { place($0, cwd: cwd) }
        }

        func place(_ word: Word, cwd: String?) -> Target {
            let text = word.text
            if CommandReview.isBroad(word.raw) || CommandReview.isBroad(text) { return Target(place: .broad, text: word.raw) }
            // `find -exec`'s and `xargs -I`'s placeholder is whatever was found.
            if text.contains("{}") { return Target(place: .unknown, text: word.raw) }
            if word.expands {
                // `$HOME/x`, `${HOME}/x` and `$TMPDIR/x` say where they are; any other variable does not.
                if CommandReview.homeVariable(text), let path = resolve(CommandReview.expandHome(text, home: home), cwd: cwd) {
                    return Target(place: classify(path), text: word.raw)
                }
                // The variable itself, not a longer name it begins: `$TMPDIR_BACKUP/x` is no temporary folder.
                if ["$TMPDIR", "${TMPDIR}"].contains(where: { text == $0 || text.hasPrefix($0 + "/") }) {
                    return Target(place: .temporary, text: word.raw)
                }
                return Target(place: .unknown, text: word.raw)
            }
            guard let path = resolve(text, cwd: cwd) else { return Target(place: .unknown, text: word.raw) }
            return Target(place: classify(path), text: word.raw)
        }

        /// A write's destination, when it is under Library or /etc.
        func systemTarget(_ word: Word, cwd: String?) -> Target? {
            var text = word.text
            if word.expands {
                guard CommandReview.homeVariable(text) else { return nil }
                text = CommandReview.expandHome(text, home: home)
            }
            guard let path = resolve(text, cwd: cwd) else { return nil }
            let roots = [home + "/Library", "/Library", "/etc", "/private/etc"]
            guard roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return nil }
            return Target(place: classify(path), text: word.raw)
        }

        /// An absolute, lexically normalised path, or nil when the folder a relative path is relative to is unknown.
        func resolve(_ text: String, cwd: String?) -> String? {
            var path = text
            if path == "~" || path.hasPrefix("~/") { path = home + path.dropFirst() }
            else if path.hasPrefix("~") { return nil }   // `~user`
            if !path.hasPrefix("/") {
                guard let cwd else { return nil }
                // The folder is normalised already, so only the words after it are walked: normalising folder and all for
                // each target cost the folder's length every time (60,000 targets under a long folder took 2 s). Not for
                // a path whose first Character joins the slash before it, which the whole path split another way.
                if cwd.hasPrefix("/"), ("/" + path).first == "/" { return CommandReview.normalized(path, under: cwd) }
                path = cwd + "/" + path
            }
            return CommandReview.normalized(path)
        }

        func classify(_ path: String) -> Place {
            let temporary = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
            if temporary.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return .temporary }
            // The project folder itself, the home folder and the root are whole trees, not places inside one. So is a
            // folder holding either: `rm -rf ../..` from the project, or `/Users`, read "outside the project and your
            // home folder" while it took both.
            if path == "/" || path == home || path == project || home.hasPrefix(path + "/")
                || project.map({ $0.hasPrefix(path + "/") }) == true { return .broad }
            if let project, projectStandsApart, path.hasPrefix(project + "/") { return .insideProject }
            if path.hasPrefix(home + "/") { return .home }
            return .elsewhere
        }
    }

    // MARK: Pieces

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
    /// Words a shell reads as grammar, not as a command, when they stand unquoted at a command position.
    static let reservedWords: Set<String> = ["do", "then", "else", "elif", "if", "while", "until", "{", "!", "[["]
    static let fetchers: Set<String> = ["curl", "wget"]
    static let sqlClients: Set<String> = ["psql", "mysql", "mariadb", "sqlite3", "duckdb", "sqlcmd", "clickhouse", "clickhouse-client",
                                          "cockroach", "pgcli", "mycli", "litecli", "usql", "snowsql"]
    /// `launchctl` subcommands that only read.
    static let launchctlReadOnly: Set<String> = ["list", "print", "print-cache", "print-disabled", "blame", "dumpstate", "help",
                                                 "version", "managerpid", "manageruid", "managername", "getenv", "examine", "error",
                                                 "variant", "hostinfo", "resolveport", "procinfo"]
    static let envArgumentOptions: Set<String> = ["-u", "-S", "-C", "-P", "--unset", "--chdir"]
    static let sudoArgumentOptions: Set<String> = ["-u", "-g", "-C", "-D", "-h", "-p", "-U", "-T", "-r", "-t", "-c", "--user", "--group",
                                                   "--close-from", "--chdir", "--host", "--prompt", "--other-user", "--command-timeout",
                                                   "--role", "--type"]

    /// `/usr/bin/rm` and `\rm` are `rm`.
    static func commandName(_ text: String) -> String {
        let base = text.split(separator: "/").last.map(String.init) ?? text
        return base.hasPrefix("\\") ? String(base.dropFirst()) : base
    }

    /// The command a simple command runs, past its assignments and what runs it: a `sudo`, an `env`, the brace that
    /// opens a group. `curl … | env bash` and `curl … | { bash; }` read as `env` and `{`, so neither download was
    /// found running in a shell.
    static func name(of words: [Word]) -> String {
        var rest = words[...]
        while true {
            while let w = rest.first, isAssignment(w) { rest = rest.dropFirst() }
            guard let w = rest.first else { return "" }
            switch commandName(w.text) {
            case "{" where w.raw == "{": rest = rest.dropFirst()
            case "sudo", "doas": rest = dropOptions(rest.dropFirst(), withArgument: sudoArgumentOptions)
            case "env": rest = dropOptions(rest.dropFirst(), withArgument: envArgumentOptions)
            default: return commandName(w.text)
            }
        }
    }

    static func isAssignment(_ word: Word) -> Bool {
        guard let eq = word.raw.firstIndex(of: "="), eq != word.raw.startIndex else { return false }
        let name = word.raw[..<eq]
        guard let head = name.first, head == "_" || (head.isASCII && head.isLetter) else { return false }
        return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// The words after a wrapper's own options. `withArgument` names the options that take the next word.
    ///
    /// A cluster of one-letter options is read a letter at a time, as `getopt` reads it: the first letter that takes an
    /// argument takes the rest of the cluster, or the next word when it is the last. Read as one word, `-Hu` in
    /// `sudo -Hu deploy rm -rf /srv/app` left `deploy` as the command, and the delete was never reviewed.
    static func dropOptions(_ words: ArraySlice<Word>, withArgument: Set<String>,
                            optionalBoolean: Set<String> = []) -> ArraySlice<Word> {
        var rest = words
        while let w = rest.first, w.text.hasPrefix("-"), w.text != "-" {
            rest = rest.dropFirst()
            if w.text == "--" { break }
            if optionalBoolean.contains(w.text) {
                if let value = rest.first?.text, value == "true" || value == "false" { rest = rest.dropFirst() }
                continue
            }
            if withArgument.contains(w.text) { rest = rest.dropFirst(); continue }
            guard !w.text.hasPrefix("--") else { continue }
            let letters = Array(w.text.dropFirst())
            if let taker = letters.firstIndex(where: { withArgument.contains("-" + String($0)) }), taker == letters.count - 1 {
                rest = rest.dropFirst()
            }
        }
        return rest
    }

    /// The first word after a command that is not an option: `npm publish --tag x` → `publish`.
    static func subcommand(_ args: [Word]) -> String? {
        args.first { !$0.text.hasPrefix("-") }?.text
    }

    private static let packageArgumentOptions: Set<String> = [
        "--registry", "--tag", "--access", "--otp", "--workspace", "-w", "--prefix", "--userconfig",
        "--globalconfig", "--cache", "--loglevel", "--cwd", "--dir", "-C", "--directory", "--project", "-P",
        "--filter", "-F", "--config", "--config-file", "--color", "--cache-dir", "--python", "-Z"
    ]

    static func packageSubcommand(_ args: [Word]) -> String? {
        // Cargo's +toolchain selector is before the subcommand, just as the global options are.
        var rest = args[...]
        if rest.first?.text.hasPrefix("+") == true { rest = rest.dropFirst() }
        return dropOptions(rest, withArgument: packageArgumentOptions, optionalBoolean: ["--dry-run"]).first?.text
    }

    /// `yarn workspaces foreach`'s options that take the next word.
    private static let yarnForeachArgumentOptions: Set<String> = ["-j", "--jobs", "--include", "--exclude", "--from"]

    /// Whether a `yarn` command publishes. Yarn 1 publishes with `yarn publish`; Yarn 2 and later with `yarn npm publish`,
    /// which `yarn workspace <name> …` runs in one workspace and `yarn workspaces foreach [options] …` in each. Read as
    /// npm's commands are, the subcommand of `yarn npm publish` was `npm`, and no Yarn 2 publish was ever listed.
    static func yarnPublishes(_ args: ArraySlice<Word>, nested: Bool = false) -> Bool {
        let rest = dropOptions(args, withArgument: packageArgumentOptions, optionalBoolean: ["--dry-run"])
        guard let sub = rest.first?.text else { return false }
        switch sub {
        case "publish":
            return true
        case "npm":
            return dropOptions(rest.dropFirst(), withArgument: packageArgumentOptions).first?.text == "publish"
        case "workspace" where !nested:
            return yarnPublishes(rest.dropFirst(2), nested: true)
        case "workspaces" where !nested:
            guard rest.dropFirst().first?.text == "foreach" else { return false }
            return yarnPublishes(dropOptions(rest.dropFirst(2), withArgument: yarnForeachArgumentOptions), nested: true)
        default:
            return false
        }
    }

    static func isDryRun(_ args: [Word]) -> Bool {
        var dryRun = false
        var rest = args[...]
        while let word = rest.first {
            rest = rest.dropFirst()
            if word.text == "--" { break }
            if word.text == "--dry-run" {
                dryRun = true
                if let value = rest.first?.text, value == "true" || value == "false" {
                    dryRun = value == "true"
                    rest = rest.dropFirst()
                }
            } else if word.text == "--dry-run=true" { dryRun = true }
            else if word.text == "--no-dry-run" || word.text == "--dry-run=false" { dryRun = false }
            else if packageArgumentOptions.contains(word.text) { rest = rest.dropFirst() }
        }
        return dryRun
    }

    static func dropsSQL(_ text: String) -> Bool {
        guard text.count >= 10 else { return false }
        return text.range(of: #"\bdrop\s+(table|database|schema)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The same targets `SecurityScanner`'s `destructive.rm` rule is about — `/`, `~`, `$HOME`, `*`, `..`, with an
    /// optional trailing `/` or `/*` — read from one shared pattern so the two cannot drift apart.
    static func isBroad(_ word: String) -> Bool {
        var w = word
        if w.count >= 2, (w.hasPrefix("\"") && w.hasSuffix("\"")) || (w.hasPrefix("'") && w.hasSuffix("'")) { w = String(w.dropFirst().dropLast()) }
        return w.range(of: "^" + SecurityScanner.broadTargetPattern + "$", options: .regularExpression) != nil
    }

    static func homeVariable(_ text: String) -> Bool {
        text == "$HOME" || text == "${HOME}" || text.hasPrefix("$HOME/") || text.hasPrefix("${HOME}/")
    }

    static func expandHome(_ text: String, home: String) -> String {
        if text.hasPrefix("${HOME}") { return home + text.dropFirst("${HOME}".count) }
        if text.hasPrefix("$HOME") { return home + text.dropFirst("$HOME".count) }
        return text
    }

    /// `.` and `..` resolved, repeated and trailing slashes dropped, `/private/tmp` and `/private/var` spelled as
    /// macOS shows them. Lexical: nothing on disk is consulted, so a review is the same on every Mac that reads the
    /// same transcript.
    static func normalized(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        return macSpelling("/" + parts.joined(separator: "/"))
    }

    /// A relative `path` under `folder`, which is absolute and already normalised: what `normalized(folder + "/" + path)`
    /// answers, without splitting `folder` again. A `..` the path's own parts do not absorb takes a part off the folder.
    static func normalized(_ path: String, under folder: String) -> String {
        var kept: [Substring] = []
        var up = 0
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if kept.isEmpty { up += 1 } else { kept.removeLast() }; continue }
            kept.append(part)
        }
        var base: Substring = folder == "/" ? "" : folder[...]
        for _ in 0..<up {
            guard let slash = base.lastIndex(of: "/") else { break }
            base = base[..<slash]
        }
        var out = String(base)
        for part in kept { out += "/"; out += part }
        return macSpelling(out.isEmpty ? "/" : out)
    }

    /// `/private/tmp`, `/private/var` and `/private/etc` as macOS shows them.
    private static func macSpelling(_ path: String) -> String {
        var out = path
        for prefix in ["/private/tmp", "/private/var", "/private/etc"] where out == prefix || out.hasPrefix(prefix + "/") {
            out = String(out.dropFirst("/private".count))
        }
        return out
    }
}
