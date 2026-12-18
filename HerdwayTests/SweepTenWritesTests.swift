import Testing
import Foundation
@testable import Herdway

/// Regressions for the config parsers and the write path, from the 2026-09-15 bug sweep. Each was confirmed to
/// fail without its fix. What the agents accept is taken from the agents: Claude Code 2.1.272's bundle for how it
/// parses settings and front matter, and Codex CLI 0.148.0's own loader for every TOML shape below that is
/// asserted to load or to be refused.

// MARK: - JSON edits to a CRLF settings file

/// `"\r\n"` is one `Character`. The splice tokenizer, the inline test, the final-newline check and the diff all
/// compared one `Character` at a time with `"\n"`, so in a CRLF file every line break was a phantom member:
/// removing the last server or override cut from it and left `"alpha",␍⏎    ␍⏎  ]`. Foundation accepts that
/// trailing comma, so the round-trip check passed; Claude Code's `JSON.parse` does not, and ignores every
/// setting in the file.
@Suite(.sandboxedWrites)
struct SweepTenCRLFSpliceTests {
    private let settings = "{\n  \"model\": \"opus\",\n  \"disabledMcpjsonServers\": [\n    \"alpha\",\n    \"beta\"\n  ],\n  \"skillOverrides\": {\n    \"deploy\": \"off\",\n    \"review\": \"off\"\n  }\n}\n"

    /// One edit, planned on the file written with LF and again with CRLF.
    private func planned(_ purpose: String, _ plan: (String) throws -> [ClaudeSettingsEditor.PlannedFile]) throws -> (lf: String, crlf: String) {
        var out: [String] = []
        for newline in ["\n", "\r\n"] {
            let file = TestSandbox.tempDirectory(purpose).appending(path: "settings.local.json")
            try Data(settings.replacingOccurrences(of: "\n", with: newline).utf8).write(to: file)
            out.append(try #require(try plan(file.path).first).renderedText)
        }
        return (out[0], out[1])
    }

    private func expectSameEditInBothLineEndings(_ r: (lf: String, crlf: String)) {
        #expect(JSONC.strictError(Data(r.crlf.utf8)) == nil, "\(r.crlf.debugDescription)")
        #expect(r.crlf == r.lf.replacingOccurrences(of: "\n", with: "\r\n"), "\(r.crlf.debugDescription)")
    }

    @Test func enablingTheLastListedServer() throws {
        expectSameEditInBothLineEndings(try planned("crlf-list-remove") {
            try ClaudeSettingsEditor.planListMembership(file: $0, key: "disabledMcpjsonServers", value: "beta", present: false)
        })
    }

    @Test func enablingTheLastOverriddenSkill() throws {
        expectSameEditInBothLineEndings(try planned("crlf-override-remove") {
            try ClaudeSettingsEditor.planSkillOverride(file: $0, name: "review", mode: "on")
        })
    }

    @Test func disablingAnotherServer() throws {
        expectSameEditInBothLineEndings(try planned("crlf-list-append") {
            try ClaudeSettingsEditor.planListMembership(file: $0, key: "disabledMcpjsonServers", value: "gamma", present: true)
        })
    }

    @Test func settingANewKey() throws {
        expectSameEditInBothLineEndings(try planned("crlf-set") {
            try ClaudeSettingsEditor.planSet(file: $0, key: "skillListingBudgetFraction", jsonValue: "0.02")
        })
    }

    /// The preview of such an edit: one line out, not the whole file out and the whole file in.
    @Test func theDiffOfACRLFFileIsLineByLine() {
        let diff = LineDiff.between("a\r\nb\r\nc\r\n", "a\r\nB\r\nc\r\n")
        #expect(diff.added == 1 && diff.removed == 1)
        #expect(diff.hunks.flatMap(\.lines).first { $0.op == .remove }?.text == "b")
    }
}

// MARK: - The whole-object render

@Suite struct SweepTenOrderedRenderTests {
    /// Every object in one array shares one key-order list, so two hook matchers listed each key twice and the
    /// render wrote every key of each matcher twice.
    @Test func objectsInOneArrayWriteEachKeyOnce() throws {
        let original = "{\n  \"hooks\": {\n    \"PreToolUse\": [\n      {\"matcher\": \"Bash\", \"hooks\": []},\n      {\"matcher\": \"Edit\", \"hooks\": []}\n    ]\n  }\n}\n"
        let object = try #require(JSONC.parse(Data(original.utf8)) as? [String: Any])
        let rendered = OrderedJSON.render(object, like: original)
        #expect(rendered.components(separatedBy: "\"matcher\"").count - 1 == 2, "\(rendered)")
        #expect(rendered.components(separatedBy: "\"hooks\"").count - 1 == 3, "\(rendered)")
    }
}

// MARK: - "On disk" for a folder

@Suite(.sandboxedWrites)
struct SweepTenOnDiskTests {
    /// `FS.fileSize` has no answer for a folder, and nearly every item the Doctor offers to trash is one.
    @Test func aFolderIsMeasuredByWhatItHolds() throws {
        let dir = TestSandbox.tempDirectory("on-disk")
        try Data(repeating: 7, count: 64_000).write(to: dir.appending(path: "cache.bin"))
        let sample = try #require(FixMetric(kind: .bytesOnDisk, label: "On disk", paths: [dir.path]).sample(from: FixMetric.Source()))
        #expect(sample.value >= 64_000)
        #expect(FS.bytesOnDisk(dir) >= 64_000)
    }
}

// MARK: - config.toml

@Suite struct SweepTenCodexTOMLTests {
    /// Codex: "cannot extend value of type inline table with a dotted key", and no session starts.
    @Test func aHeaderReachingIntoAnInlineTableOrAStaticArrayIsRefused() {
        for text in [
            "skills = { include_instructions = true }\n\n[[skills.config]]\npath = \"/x/SKILL.md\"\nenabled = false\n",
            "[skills]\nconfig = [ { path = \"/y/SKILL.md\", enabled = false } ]\n\n[[skills.config]]\npath = \"/x/SKILL.md\"\nenabled = false\n",
            "[mcp_servers]\ngithub = { command = \"gh\" }\n\n[mcp_servers.github.env]\nTOKEN = \"x\"\n",
        ] {
            #expect(!TOMLParser.parse(text).inlineExtendedTables.isEmpty, "\(text)")
            #expect(throws: (any Error).self) { try CodexConfigEditor.validate(text) }
        }
        // What "Disable for Codex" appends to such a file is refused before anything is written.
        let edited = CodexConfigEditor.skillEnabledEdit("skills = { include_instructions = true }\n", path: "/x/pdf", enabled: false)
        #expect(throws: (any Error).self) { try CodexConfigEditor.validate(edited) }
    }

    /// Shapes Codex loads, around the same values.
    @Test func validShapesAroundInlineValuesAreNotRefused() throws {
        for text in [
            "[[skills.config]]\npath = \"/x/SKILL.md\"\nenabled = false\n\n[skills]\ninclude_instructions = true\n",
            "[[a]]\nb = { c = 1 }\n[[a]]\n[a.b]\nc = 2\n",
            "[fruit]\napple.color = \"red\"\n[fruit.apple.texture]\nsmooth = true\n",
        ] {
            #expect(TOMLParser.parse(text).inlineExtendedTables.isEmpty, "\(text)")
            try CodexConfigEditor.validate(text)
        }
    }

    /// `[skills]` implied by `[[skills.config]]` is written nowhere, and Codex loads a `[skills]` header added
    /// after it. The budget fix refused it as "written inline" on every file where a skill had been switched off.
    @Test func aTableImpliedByTheHeadersBelowItTakesAHeader() throws {
        let text = "[[skills.config]]\npath = \"/x/SKILL.md\"\nenabled = false\n"
        let out = try CodexConfigEditor.set(key: "max_context_tokens", literal: "8000", inTable: "skills", text: text)
        try CodexConfigEditor.validate(out)
        #expect(TOMLParser.parse(out).value(at: ["skills", "max_context_tokens"])?.int == 8000)
        #expect(TOMLParser.parse(out).value(at: ["skills", "config"])?.array?.count == 1)
        // A table an assignment writes is still left to the user.
        for written in ["skills = { include_instructions = true }\n", "skills.include_instructions = true\n"] {
            #expect(throws: (any Error).self) { try CodexConfigEditor.set(key: "max_context_tokens", literal: "8000", inTable: "skills", text: written) }
        }
    }

    /// Codex loads sub-tables under each element of an array of tables; Herdway called the second one a redefinition
    /// and refused every edit to — and every undo into — such a file.
    @Test func eachArrayElementDefinesItsOwnSubTables() throws {
        let text = "[[skills.config]]\npath = \"/a/SKILL.md\"\nenabled = false\n[skills.config.metadata]\nk = 1\n\n[[skills.config]]\npath = \"/b/SKILL.md\"\nenabled = false\n[skills.config.metadata]\nk = 2\n"
        #expect(TOMLParser.parse(text).redefinedTables.isEmpty)
        try CodexConfigEditor.validate(text)
        #expect(TOMLParser.parse("[[a]]\n[a.m]\nk = 1\n[a.m]\nk = 2\n").redefinedTables == ["a.m"])
    }

    @Test func removingAnEntryKeepsTheCommentHeadingTheNextSection() {
        let text = "model = \"o3\"\n\n[[skills.config]]\npath = \"/a/SKILL.md\"\nenabled = false\n\n# ---- MCP servers ----\n[mcp_servers.github]\ncommand = \"gh\"\n"
        let out = TOMLEditor.removeArrayTable("skills.config", whereKey: "path", equals: TOMLEditor.quote("/a/SKILL.md"), text: text)
        #expect(out == "model = \"o3\"\n\n# ---- MCP servers ----\n[mcp_servers.github]\ncommand = \"gh\"\n")
    }

    @Test func aMultiLineStringDecodesEveryEscape() {
        #expect(TOMLParser.parse("a = \"\"\"caf\\u00e9 \\U0001F600\\b\\f\"\"\"\n")["a"]?.string == "café 😀\u{8}\u{C}")
    }
}

// MARK: - "Enable for Codex"

@Suite(.sandboxedWrites)
struct SweepTenCodexSkillSwitchTests {
    private func rule(_ text: String, _ dir: String, name: String) -> CodexConfig.SkillRule? {
        CodexConfig(home: FS.home, configPath: "", text: text).codexSkillRule(skillFile: dir + "/SKILL.md", directory: dir, name: name)
    }

    /// Codex expands `~` in a `path` rule, and so does the scanner; the editor matched the literal text, found
    /// nothing to remove, and the preview said "Nothing would change" over a skill that stayed disabled.
    @Test func aPathRuleSpelledWithATildeIsRemoved() throws {
        let dir = FS.home.appending(path: ".codex/skills/herdway-sweep-ten-pdf").path   // named, never created
        let text = "[[skills.config]]\npath = \"~/.codex/skills/herdway-sweep-ten-pdf/SKILL.md\"\nenabled = false\n"
        #expect(rule(text, dir, name: "herdway-sweep-ten-pdf") != nil)
        let out = CodexConfigEditor.skillEnabledEdit(text, path: dir, enabled: true)
        #expect(rule(out, dir, name: "herdway-sweep-ten-pdf") == nil, "\(out)")
        try CodexConfigEditor.validate(out)
    }

    /// A `name` rule — what Codex's own app server writes — is enabled by a `path` rule after it: the last rule to
    /// select a skill decides.
    @Test func aSkillHeldByANameRuleIsEnabled() throws {
        let dir = TestSandbox.tempDirectory("codex-name-rule").appending(path: "pdf-tools")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: pdf\ndescription: d\n---\nbody\n".write(to: dir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let text = "[[skills.config]]\nname = \"pdf\"\nenabled = false\n"
        #expect(rule(text, dir.path, name: "pdf") != nil)
        let out = CodexConfigEditor.skillEnabledEdit(text, path: dir.path, enabled: true)
        #expect(rule(out, dir.path, name: "pdf") == nil, "\(out)")
        try CodexConfigEditor.validate(out)
    }
}

// MARK: - Front matter

@Suite struct SweepTenFrontMatterTests {
    /// Claude Code parses front matter with `Bun.YAML.parse`, and a quoted string may run across lines.
    @Test func aQuotedDescriptionMayRunOntoTheNextLine() {
        let fm = FrontMatter.parse("---\nname: reviewer\ndescription: \"Reviews code when asked\n  and explains every finding\"\ntools: Read, Grep\n---\nbody\n")
        #expect(fm.parseError == nil)
        #expect(fm.string("description") == "Reviews code when asked and explains every finding")
        #expect(fm.stringList("tools") == ["Read", "Grep"])
    }

    @Test func aValueMayStartOnTheLineBelowItsKey() {
        let fm = FrontMatter.parse("---\nname: pdf\ndescription:\n  Use this skill to fill PDF forms\n  and extract tables\nlicense: MIT\n---\n")
        #expect(fm.parseError == nil)
        #expect(fm.string("description") == "Use this skill to fill PDF forms and extract tables")
        #expect(fm.string("license") == "MIT")
    }

    /// Claude Code's `^---\s*\n` and Codex's `line.trim() == "---"` both take a marker line that ends in whitespace.
    @Test func aMarkerLineMayEndInWhitespace() {
        let fm = FrontMatter.parse("--- \nname: a\n---\t\nbody\n")
        #expect(fm.hasFrontMatter)
        #expect(fm.parseError == nil)
        #expect(fm.string("name") == "a")
        #expect(fm.body == "body\n")
    }

    @Test func aNestedKeyDoesNotStandInForATopLevelOneAfterAnError() {
        let fm = FrontMatter.parse("---\nname: outer\nmetadata:\n  name: inner\nthis line is not a key\n---\n")
        #expect(fm.parseError != nil)
        #expect(fm.string("name") == "outer")
    }

    @Test func quotesEscapesAndURLsInValues() {
        let fm = FrontMatter.parse("---\nname: a\ndescription: \"Run \\\"make # all\\\" first, caf\\u00e9\"\nnote: 'Don''t use # here'\nallowed-tools: [\"Bash(make # all)\", Read]\nmcpServers:\n  - url: https://example.com/mcp\n    type: http\n---\n")
        #expect(fm.parseError == nil)
        #expect(fm.string("description") == "Run \"make # all\" first, café")
        #expect(fm.string("note") == "Don't use # here")
        #expect(fm.stringList("allowed-tools") == ["Bash(make # all)", "Read"])
        let server = fm["mcpServers"]?.listValue?.first?.mapValue
        #expect(server?["url"]?.stringValue == "https://example.com/mcp")
        #expect(server?["type"]?.stringValue == "http")
    }
}

// MARK: - Claude settings Claude Code rejects

/// Claude Code 2.1.272 reads a settings file with `JSON.parse` and takes nothing from one that fails it. Read
/// leniently, a comment or a trailing comma left every value in the file listed as in force.
@Suite(.sandboxedWrites)
struct SweepTenStrictClaudeSettingsTests {
    @Test func whatJSONParseRejects() {
        #expect(JSONC.strictError(Data("{\"a\": 1,}".utf8)) != nil)
        #expect(JSONC.strictError(Data("{\"a\": [1,\r\n]}".utf8)) != nil)
        #expect(JSONC.strictError(Data("{\n  // note\n  \"a\": 1\n}".utf8)) != nil)
        #expect(JSONC.strictError(Data("{\"docs\": \"https://x/y\", \"s\": \"a,}\"}".utf8)) == nil)
        #expect(JSONC.strictError(Data("\u{FEFF}{\"a\": 1}".utf8)) == nil)
        #expect(JSONC.strictError(Data("  \n".utf8)) == nil)
    }

    @Test func aProjectSettingsFileClaudeCodeRejectsHoldsNoSetting() throws {
        let project = TestSandbox.tempDirectory("strict-project")
        let dir = project.appending(path: ".claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "{\n  \"disableAllHooks\": true,\n}\n".write(to: dir.appending(path: "settings.local.json"), atomically: true, encoding: .utf8)
        try "{\n  \"model\": \"opus\"\n}\n".write(to: dir.appending(path: "settings.json"), atomically: true, encoding: .utf8)
        let claude = ClaudeConfig(home: project, userSettingsPath: project.appending(path: "user-settings.json").path, userSettings: [:])
        #expect(claude.projectSettingsFiles(project.path).map { $0.path } == [dir.appending(path: "settings.json").path])
        #expect(!claude.disablesAllHooks(project: project.path))
    }

    @Test func aRetentionInARejectedFileIsNotInForce() throws {
        let home = TestSandbox.tempDirectory("strict-retention")
        try "{ \"cleanupPeriodDays\": 7, }".write(to: home.appending(path: "settings.json"), atomically: true, encoding: .utf8)
        #expect(ClaudeConfig.retention(home: home).isDefault)
    }

    /// Kept by a splice the edit is inert; dropped by a render it switches on every setting the agent was ignoring.
    @Test func theEditorLeavesARejectedFileToTheUser() throws {
        let f = TestSandbox.tempDirectory("strict-editor").appending(path: "settings.json").path
        let original = "{\n  \"model\": \"opus\",\n}\n"
        try original.write(toFile: f, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try ClaudeSettingsEditor.set(file: f, key: "skillListingBudgetFraction", jsonValue: "0.02") }
        #expect(try String(contentsOfFile: f, encoding: .utf8) == original)
    }
}
