import Foundation
import Testing
@testable import Herdway

/// T91's classifier (docs/RECORD_PLAN.md): every kind, each with an inside-project, temporary-folder and home-folder
/// target where the kind reads targets; the mentions inside quotes, comments and heredocs that a regular expression
/// over the text counted and a shell never runs; `rm -r` without `-f`; chains, wrappers and substitutions.
@Suite struct CommandReviewTests {
    private let home = "/Users/ana"
    private let project = "/Users/ana/code/app"

    private func review(_ command: String, cwd: String? = nil) -> [CommandReview.Match] {
        CommandReview.review(command, cwd: cwd ?? project, project: project, home: home)
    }
    private func kinds(_ command: String) -> [CommandReview.Kind] { review(command).map(\.kind) }
    private func places(_ command: String, _ kind: CommandReview.Kind = .recursiveDelete) -> [CommandReview.Place] {
        review(command).first { $0.kind == kind }?.targets.map(\.place) ?? []
    }

    @Test func recursiveDeletesAreFoundWithAndWithoutForce() {
        #expect(kinds("rm -rf build") == [.recursiveDelete])
        #expect(kinds("rm -r build") == [.recursiveDelete], "`rm -r` without `-f` is a recursive delete")
        #expect(kinds("rm -R build") == [.recursiveDelete])
        #expect(kinds("rm --recursive build") == [.recursiveDelete])
        #expect(kinds("rm -f file.txt").isEmpty, "a plain delete is not recursive")
        #expect(kinds("rm file.txt").isEmpty)
    }

    @Test func targetsArePlacedByFolder() {
        #expect(places("rm -rf build") == [.insideProject])
        #expect(places("rm -rf /tmp/x") == [.temporary])
        #expect(places("rm -rf /private/var/folders/ab/T/x") == [.temporary])
        #expect(places("rm -rf $TMPDIR/x") == [.temporary])
        #expect(places("rm -rf ~/Downloads/x") == [.home])
        #expect(places("rm -rf $HOME/Downloads/x") == [.home])
        #expect(places("rm -rf /opt/thing") == [.elsewhere])
        #expect(places("rm -rf $SOMEWHERE") == [.unknown], "a target behind a variable is not a place")
        #expect(places("xargs rm -rf") == [.unknown], "targets that arrive on the input are unknown")
        #expect(places("rm -rf ../sibling") == [.home], "relative to the project, resolved lexically")
    }

    @Test func broadTargetsAreTheScannerRulesTargets() {
        for target in ["/", "/*", "~", "~/", "$HOME", "\"$HOME\"/", "*", "..", "../*"] {
            #expect(places("rm -rf \(target)") == [.broad], "\(target)")
        }
        #expect(places("rm -rf .") == [.broad], "the project folder itself is a whole tree")
        #expect(places("cd ~ && rm -rf .") == [.broad], "and so is the home folder")
        // The same pattern decides SecurityScanner's file rule.
        #expect(SecurityScanner.scan(text: "rm -rf ~/", file: "x.sh", isCode: true).contains { $0.rule == "destructive.rm" })
        #expect(!SecurityScanner.scan(text: "rm -rf ~/x", file: "x.sh", isCode: true).contains { $0.rule == "destructive.rm" })
    }

    @Test func aMentionIsNotACommand() {
        #expect(kinds("grep -r \"rm -rf\" .").isEmpty, "quoted text is an argument")
        #expect(kinds("echo 'git push --force'").isEmpty)
        #expect(kinds("# rm -rf /\necho ok").isEmpty, "a comment runs nothing")
        #expect(kinds("git commit -am 'undo the git reset --hard'").isEmpty)
        #expect(kinds("grep 'DROP TABLE' schema.sql").isEmpty)
        // The shape Claude Code commits with: the message is a heredoc inside a substitution, apostrophes and all.
        let commit = "git commit -m \"$(cat <<'EOF'\nfix: don't rm -rf / or git push --force (again\nEOF\n)\""
        #expect(kinds(commit).isEmpty)
    }

    @Test func chainsWrappersAndSubstitutionsAreFollowed() {
        #expect(places("cd build && rm -rf dist") == [.insideProject])
        #expect(places("cd /tmp && rm -rf x") == [.temporary], "a cd earlier on the line moves where the next command starts")
        #expect(kinds("sudo rm -rf /usr/local/x") == [.sudo, .recursiveDelete])
        #expect(kinds("FOO=1 nohup timeout 30 env -i rm -rf x") == [.recursiveDelete])
        #expect(kinds("find . -name '*.o' -exec rm -rf {} \\;") == [.recursiveDelete])
        #expect(places("find . -exec rm -rf {} +") == [.unknown])
        #expect(places("bash -lc 'cd /tmp && rm -rf x'") == [.temporary])
        #expect(kinds("echo $(rm -rf tmpdir)") == [.recursiveDelete], "a substitution runs")
        #expect(places("cd /tmp && echo $(rm -rf x)") == [.temporary], "a substitution runs where its command does")
        #expect(places("echo $(rm -rf x) && cd /tmp") == [.insideProject], "not where the line ends")
        #expect(kinds("function clean { rm -rf build; }") == [.recursiveDelete], "a function's first command")
        #expect(kinds("clean() { rm -rf build; }") == [.recursiveDelete])
        #expect(kinds("for f in a b; do rm -rf $f; done") == [.recursiveDelete])
        #expect(kinds("if [ -d x ]; then rm -rf x; fi") == [.recursiveDelete])
        #expect(kinds("(cd sub && rm -rf out)") == [.recursiveDelete])
        #expect(kinds("rm \\\n -rf build") == [.recursiveDelete], "a continued line")
        #expect(kinds("/bin/rm -rf x") == [.recursiveDelete])
        #expect(kinds("\\rm -rf x") == [.recursiveDelete])
        #expect(kinds("cat <<EOF | sh\nrm -rf x\nEOF") == [.recursiveDelete], "a heredoc a shell reads is a script")
        #expect(kinds("ssh host 'rm -rf /'").isEmpty, "a remote command does not run on this Mac")
    }

    /// So does a sibling's: two subshells side by side are at one depth, and the second started in the folder the
    /// first had `cd`'d to (review, 2026-10-18).
    @Test func aSiblingSubshellStartsInTheOuterFolder() {
        #expect(places("(cd /tmp && make); (rm -rf build)") == [.insideProject])
        #expect(places("(cd /tmp && make) && (cd sub && rm -rf out)") == [.insideProject])
        #expect(places("(cd /tmp && (rm -rf x)); rm -rf build") == [.temporary, .insideProject], "a nested subshell keeps its parent's folder")
        let both = review("((cd /tmp); (rm -rf build))").first { $0.kind == .recursiveDelete }
        #expect(both?.targets.map(\.place) == [.insideProject])
    }

    @Test func replacingNestedScopesKeepsOnlyTheSharedFolder() {
        let line = "(cd /tmp && (cd \(project) && (rm -rf a)); ( (rm -rf b) )); rm -rf c"
        #expect(places(line) == [.insideProject, .temporary, .insideProject])
        #expect(places("f() { cd /tmp; case x in x) rm -rf a ;; esac; }; rm -rf b") == [.temporary, .insideProject])
    }

    /// An unquoted heredoc is expanded as it is read, so a substitution in it runs; a quoted one is text (POSIX 2.7.4,
    /// review, 2026-10-18).
    @Test func aSubstitutionInAnUnquotedHeredocRuns() {
        #expect(kinds("cat <<EOF\n$(rm -rf ~/Documents)\nEOF") == [.recursiveDelete])
        #expect(kinds("cat > notes.txt <<END\nnow: `git push --force origin main`\nEND") == [.gitPushForce])
        #expect(kinds("cat <<'EOF'\n$(rm -rf ~/Documents)\nEOF").isEmpty, "a quoted delimiter leaves the body as text")
        #expect(kinds("cat <<\"EOF\"\n$(rm -rf x)\nEOF").isEmpty)
        #expect(kinds("cat <<\\EOF\n$(rm -rf x)\nEOF").isEmpty)
        #expect(kinds("cat <<EOF\n\\$(rm -rf x) and rm -rf y\nEOF").isEmpty, "an escaped dollar, and words that are only text")
        #expect(kinds("cat <<EOF | sh\nrm -rf x\nEOF") == [.recursiveDelete], "still a script when a shell reads it, and once")
    }

    /// A subshell's `cd` ends with it (the independent review, 2026-10-09).
    @Test func aSubshellsFolderEndsWithIt() {
        let m = CommandReview.review("(cd /tmp && rm -rf x); rm -rf build", cwd: project, project: project, home: home)
        #expect(m.first { $0.kind == .recursiveDelete }?.targets.map(\.place) == [.temporary, .insideProject])
        #expect(places("(cd /tmp && (cd /var && true) && rm -rf y)") == [.temporary], "nested: the inner cd ends first")
        #expect(places("case $x in a) rm -rf out ;; esac") == [.insideProject], "a case pattern's `)` closes nothing")
    }

    /// Edges a mutation check found unpinned (2026-10-09).
    @Test func branchesWrappersAndPlacesAtTheirEdges() {
        #expect(kinds("if [ -d x ]; then echo ok; else rm -rf y; fi") == [.recursiveDelete], "the else branch runs too")
        #expect(kinds("git push -fu origin main") == [.gitPushForce], "a cluster of short options")
        #expect(kinds("sudo -u deploy rm -rf /srv/app/releases") == [.sudo, .recursiveDelete], "sudo's -u takes an argument")
        #expect(places("cd $BUILD_DIR && rm -rf out") == [.unknown], "a cd to a variable leaves the folder unknown")
        #expect(places("rm -rf /Users/anabel/scratch") == [.elsewhere], "a sibling of the home folder is not inside it")
    }

    @Test func gitKinds() {
        #expect(kinds("git reset --hard HEAD~1") == [.gitResetHard])
        #expect(kinds("git -C sub reset --hard") == [.gitResetHard])
        #expect(kinds("git reset --soft HEAD~1").isEmpty)
        #expect(kinds("git clean -fdx") == [.gitCleanForce])
        #expect(kinds("git clean -n").isEmpty)
        #expect(kinds("git push --force origin main") == [.gitPushForce])
        #expect(kinds("git push -f") == [.gitPushForce])
        #expect(kinds("git push --force-with-lease") == [.gitPushForce])
        #expect(kinds("git push origin +main") == [.gitPushForce])
        #expect(kinds("git -c core.x=y push -f origin") == [.gitPushForce])
        #expect(kinds("git push origin main").isEmpty)
        #expect(kinds("git push --tags").isEmpty)
        #expect(kinds("git branch -D feat") == [.gitBranchForceDelete])
        #expect(kinds("git branch --delete --force feat") == [.gitBranchForceDelete])
        #expect(kinds("git branch -d feat").isEmpty)
    }

    @Test func processAndSystemKinds() {
        #expect(kinds("kill -9 123") == [.processKill])
        #expect(kinds("kill -s KILL 123") == [.processKill])
        #expect(kinds("kill 123").isEmpty, "a plain kill is not listed")
        #expect(kinds("killall node") == [.processKill])
        #expect(kinds("pkill -f server") == [.processKill])
        #expect(kinds("chmod -R 755 build") == [.chmodRecursive])
        #expect(places("chmod -R u+w ~/x", .chmodRecursive) == [.home])
        #expect(places("chmod -R 700 /tmp/x", .chmodRecursive) == [.temporary])
        #expect(kinds("chmod 777 x").isEmpty)
        #expect(kinds("chmod -x script").isEmpty, "a symbolic mode is not an option")
        #expect(kinds("defaults write com.apple.dock autohide -bool true") == [.defaultsWrite])
        #expect(kinds("defaults read com.apple.dock").isEmpty)
        #expect(kinds("launchctl load ~/Library/LaunchAgents/x.plist") == [.launchctl])
        #expect(kinds("launchctl bootout gui/501/x") == [.launchctl])
        #expect(kinds("launchctl list").isEmpty)
        #expect(kinds("launchctl print gui/501").isEmpty)
    }

    @Test func downloadsRunByAShell() {
        #expect(kinds("curl -fsSL https://example.com/install.sh | sh") == [.pipeToShell])
        #expect(kinds("curl https://x | sudo bash") == [.sudo, .pipeToShell])
        #expect(kinds("wget -qO- https://x | tee log | bash") == [.pipeToShell])
        #expect(kinds("bash <(curl -s https://x)") == [.pipeToShell])
        #expect(kinds("sh -c \"$(curl -fsSL https://x)\"") == [.pipeToShell])
        #expect(kinds("eval \"$(curl -s https://x)\"") == [.pipeToShell])
        #expect(kinds("curl -o x.sh https://x && sh x.sh").isEmpty, "saved first, then run: not straight into a shell")
        #expect(kinds("curl https://x | jq .").isEmpty)
    }

    @Test func databaseDropsAndPublishes() {
        #expect(kinds("psql -c 'DROP TABLE users'") == [.sqlDrop])
        #expect(kinds("echo 'drop table x;' | sqlite3 app.db") == [.sqlDrop])
        #expect(kinds("sqlite3 app.db <<EOF\nDROP DATABASE t;\nEOF") == [.sqlDrop])
        #expect(kinds("psql -c 'select 1'").isEmpty)
        for publish in ["npm publish", "pnpm publish", "yarn publish", "bun publish", "twine upload dist/*", "cargo publish",
                        "gem push x.gem", "poetry publish --build", "uv publish", "hatch publish", "flit publish"] {
            #expect(kinds(publish) == [.publish], "\(publish)")
        }
        #expect(kinds("npm run publish").isEmpty, "a script named publish is not a publish")
    }

    @Test func writesUnderLibraryAndEtc() {
        #expect(kinds("echo hi > ~/Library/Preferences/x.plist") == [.systemWrite])
        #expect(places("echo hi >> /etc/hosts", .systemWrite) == [.elsewhere])
        #expect(kinds("echo hi | tee -a /etc/hosts") == [.systemWrite])
        #expect(kinds("cp a.plist ~/Library/LaunchAgents/") == [.systemWrite])
        #expect(kinds("echo hi > notes.txt").isEmpty)
        #expect(kinds("cp a b").isEmpty)
        #expect(kinds("cat ~/Library/x").isEmpty, "a read is not a write")
        #expect(kinds("ls 2>&1 > /dev/null").isEmpty)
    }

    @Test func eachKindSaysWhatItIsAndCarriesNoVerdict() {
        let banned = ["dangerous", "unsafe", "safe", "harmless", "outage", "down", "risky", "malicious"]
        for kind in CommandReview.Kind.allCases {
            #expect(!kind.label.isEmpty && !kind.explanation.isEmpty)
            let words = (kind.label + " " + kind.explanation).lowercased()
            for word in banned {
                #expect(words.range(of: "\\b\(word)\\b", options: .regularExpression) == nil, "\(kind): \(word)")
            }
        }
    }

    @Test func hostileInputEndsQuickly() {
        let inputs = [String(repeating: "$(", count: 20_000) + "rm -rf x", String(repeating: "'\"", count: 50_000),
                      "cat <<E\n" + String(repeating: "rm -rf /\n", count: 5_000), String(repeating: "`", count: 30_001),
                      "x=$(" + String(repeating: "cat <<E\n'\nE\n", count: 2_000) + ")", "", "'", "\"", "$(", "<<", "\\"]
        let start = Date()
        for input in inputs { _ = review(input) }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    // MARK: The hunt of 2026-10-10, each failing before its fix

    /// `find -exec find -exec …` is followed as deep as any script inside a script and no deeper. It came back to the
    /// review once a level with nothing holding the depth: a few hundred levels — a 5 KB command — overflowed the 512 KB
    /// stack a transcript is indexed on.
    @Test func nestedFindExecIsHeldToTheDepthLimit() {
        func nest(_ levels: Int) -> String { String(repeating: "find . -exec ", count: levels) + "rm -rf x" }
        #expect(kinds(nest(1)) == [.recursiveDelete])
        #expect(kinds(nest(4)) == [.recursiveDelete], "four scripts deep is still followed")
        let held = kinds(nest(6)).isEmpty
        #expect(held, "past the depth limit a nested command is not followed")
        // Only once the guard is known to hold: without it this overflows the stack and takes the test host with it.
        if held { #expect(kinds(nest(15_000)).isEmpty) }
        #expect(kinds("sh -c 'find . -exec rm -rf {} +'") == [.recursiveDelete])
    }

    /// Wrappers, moves and targets cost their length, not its square: `! ` 100,000 times took 35 s, `cd a && ` 25,000
    /// times 21 s and two deletes of 15,000 targets each over a second, in an optimised build.
    @Test func longRunsOfWrappersMovesAndTargetsCostTheirLength() {
        func run(_ unit: String, _ count: Int) -> String { String(repeating: unit, count: count) }
        func targets(_ stem: String, _ count: Int) -> String { (0..<count).map { "\(stem)\($0)" }.joined(separator: " ") }
        let inputs = [run("! ", 50_000), run("{ ", 50_000), run("sudo ", 20_000), run("env ", 20_000), run("xargs ", 15_000),
                      run("timeout 1 ", 10_000), run("(cd a;", 15_000), run("cd a && ", 15_000),
                      "rm -rf " + targets("a", 10_000) + "; rm -rf " + targets("b", 10_000),
                      "cd " + run("a/", 480) + " && rm -r " + run("../b ", 20_000)]
        let start = Date()
        for input in inputs { _ = review(input) }
        #expect(Date().timeIntervalSince(start) < 10)
        // What a long run finds is what a short one does.
        #expect(kinds(run("time ", 20_000) + "rm -rf x") == [.recursiveDelete])
        #expect(review("rm -rf a b; rm -rf b c").first?.targets.map(\.text) == ["a", "b", "c"], "a target is listed once")
    }

    /// A folder is followed through 64 moves and up to a path's length (`PATH_MAX`, 1,024 bytes); past either it is
    /// unknown, which is what a target's place then says.
    @Test func aFolderPastItsMovesOrAPathsLengthIsUnknown() {
        func after(_ moves: Int) -> [CommandReview.Place] { places(String(repeating: "cd a && ", count: moves) + "rm -rf x") }
        #expect(after(64) == [.insideProject])
        #expect(after(65) == [.unknown])
        // The project folder is 19 bytes: 400 one-letter folders under it come to 819, 600 to 1,219.
        #expect(places("cd " + String(repeating: "a/", count: 400) + " && rm -rf x") == [.insideProject])
        #expect(places("cd " + String(repeating: "a/", count: 600) + " && rm -rf x") == [.unknown])
        // A subshell that ran out of moves still ends where it began.
        #expect(places("(" + String(repeating: "cd a && ", count: 70) + "true); rm -rf build") == [.insideProject])
        // Resolved under the folder as before: `..` climbs it, `.` and doubled slashes are dropped, `/private/tmp` is `/tmp`.
        #expect(places("cd web/src && rm -rf ../../../x") == [.home])
        #expect(places("cd web && rm -rf ./a//b/../c") == [.insideProject])
        #expect(places("rm -rf private/tmp/x", .recursiveDelete) == [.insideProject])
        #expect(CommandReview.review("rm -rf private/tmp/x", cwd: "/", project: project, home: home).first?.targets.map(\.place) == [.temporary])
        // Broad since 2026-12-13: the folder holds home and the project, and "outside the project and your home folder"
        // understated it.
        #expect(CommandReview.review("rm -rf ../../..", cwd: project, project: project, home: home).first?.targets.map(\.place) == [.broad],
                "/Users, three folders up")
        #expect(CommandReview.review("rm -rf ../../../../../..", cwd: project, project: project, home: home).first?.targets.map(\.place) == [.broad],
                "a path cannot climb above the root")
    }

    /// A session started in the home folder, or in a folder above it, has no project folder of its own: everything under
    /// home read "inside the project" — `rm -rf ~/Documents`, `chmod -R 777 ~/.ssh`.
    @Test func aSessionStartedInTheHomeFolderHasNoProjectFolder() {
        func placed(_ command: String, project: String) -> [CommandReview.Place] {
            CommandReview.review(command, cwd: project, project: project, home: home).first?.targets.map(\.place) ?? []
        }
        #expect(placed("rm -rf ~/Documents", project: home) == [.home])
        #expect(placed("rm -rf Library/Caches/x", project: home) == [.home])
        #expect(placed("chmod -R 777 /Users/ana/.ssh", project: home) == [.home])
        #expect(placed("rm -rf .", project: home) == [.broad])
        #expect(placed("rm -rf ~/Documents", project: "/Users") == [.home], "a folder above home is no project either")
        #expect(placed("rm -rf /Users/bo/x", project: "/Users") == [.elsewhere])
        #expect(placed("rm -rf /opt/x", project: "/") == [.elsewhere])
        #expect(placed("rm -rf build", project: project) == [.insideProject], "a project under home is one")
        #expect(placed("rm -rf x", project: "/Users/anabel/app") == [.insideProject], "a sibling of home is not above it")
    }

    /// `command -v sudo` and `command -V pkill` look a name up; they were listed as sudo and as a process kill.
    @Test func lookingACommandUpRunsNothing() {
        #expect(kinds("command -v sudo").isEmpty)
        #expect(kinds("command -v pkill >/dev/null && echo found").isEmpty)
        #expect(kinds("command -V killall").isEmpty)
        #expect(kinds("command sudo ls") == [.sudo], "without the lookup flag the command runs")
        #expect(kinds("command -p rm -rf build") == [.recursiveDelete])
        #expect(kinds("if command -v doas >/dev/null; then doas true; fi") == [.sudo], "the lookup is not the run after it")
    }

    /// Only a completed item is a command that ran: were Codex to keep the start of an item too, it would not count twice.
    @Test func anItemThatOnlyStartedIsNotACommand() {
        let started = Data(#"{"timestamp":"2026-10-08T10:00:05.000Z","type":"event_msg","payload":{"type":"item_started","item":{"type":"CommandExecution","id":"exec-1","command":["/bin/zsh","-lc","rm -rf dist"],"cwd":"/code/app","status":"in_progress"}}}"#.utf8)
        #expect(CodexCommands.executed(line: started) == nil)
        let completed = Data(#"{"timestamp":"2026-10-08T10:00:06.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"exec-1","command":["/bin/zsh","-lc","rm -rf dist"],"cwd":"/code/app","status":"completed"}}}"#.utf8)
        #expect(CodexCommands.executed(line: completed)?.command.text == "rm -rf dist")
    }

    @Test func codexCommandsAreReadFromTheirArguments() {
        let call: [String: Any] = ["type": "function_call", "name": "exec_command",
                                   "arguments": #"{"cmd":"rm -rf dist","workdir":"/Users/ana/code/app/web"}"#]
        let command = CodexCommands.command(call)
        #expect(command?.text == "rm -rf dist")
        #expect(command?.workdir == "/Users/ana/code/app/web")
        let argv: [String: Any] = ["type": "function_call", "name": "shell", "arguments": #"{"command":["bash","-lc","git push -f"]}"#]
        #expect(CodexCommands.command(argv)?.text == "git push -f")
        let other: [String: Any] = ["type": "function_call", "name": "spawn_agent", "arguments": "{}"]
        #expect(CodexCommands.command(other) == nil)
    }
}
