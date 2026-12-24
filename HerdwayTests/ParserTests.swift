import Testing
import Foundation
@testable import Herdway

@Suite struct TranscriptTimestampTests {
    @Test func commonUTCTimestampsKeepTheExistingMillisecondRepresentation() throws {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        for day in ["1969-12-31", "2000-02-29", "2026-10-17", "2038-01-19"] {
            let base = day + "T23:59:59"
            #expect(ClaudeTranscripts.date(base + "Z") == plain.date(from: base + "Z"))
            for millisecond in stride(from: 0, through: 999, by: 7) {
                let stamp = base + String(format: ".%03dZ", millisecond)
                #expect(ClaudeTranscripts.date(stamp) == fractional.date(from: stamp), "\(stamp)")
            }
        }
    }

    @Test(arguments: ["2026-10-17T12:34:56.123456Z", "2026-10-17T12:34:56.1Z",
                      "2026-10-17T12:34:56.123+05:30", "2026-10-17T12:34:56-04:00",
                      "2026-10-17T12:34:56.123Zextra", "", "not-a-date"])
    func uncommonFormatsKeepTheExistingFallback(_ stamp: String) {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        #expect(ClaudeTranscripts.date(stamp) == (fractional.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)))
        #expect(ClaudeTranscripts.date(nil) == nil)
    }
}

@Suite(.sandboxedWrites)
struct FrontMatterTests {
    @Test func descriptionWithABlockIndicatorBelowItsKeyUsesBlockFormatting() {
        for (style, expected) in [("|-", "Reviews\nchanges."), (">-", "Reviews changes.")] {
            let doc = FrontMatter.parse("---\ndescription:\n  \(style)\n    Reviews\n    changes.\nname: review\n---\n")
            #expect(doc.parseError == nil)
            #expect(doc.string("description") == expected)
            #expect(doc.string("name") == "review")
        }
    }

    @Test func quotedMappingKeysDecodeEscapesInBlockAndFlowCollections() {
        let doc = FrontMatter.parse(#"""
        ---
        "na\u006de": review
        items:
          - 'it''s enabled': true
        flow: {"say \"hello\"": [one, two]}
        ---
        """#)
        #expect(doc.parseError == nil)
        #expect(doc.string("name") == "review")
        #expect(doc["items"]?.listValue?.first?.mapValue?["it's enabled"] == .bool(true))
        #expect(doc["flow"]?.mapValue?["say \"hello\""]?.stringList == ["one", "two"])
    }

    @Test func parsesFoldedScalarAndLists() {
        let text = """
        ---
        name: release-check
        description: >-
          Verification discipline for release checks: assign every finding a state
          (OPEN/BLOCKED), and keep an open-questions ledger.
          Use continuously.
        allowed-tools: Bash(git add *) Bash(git commit *)
        tools: Read, Write, Edit
        disable-model-invocation: yes
        paths:
          - "src/**/*.ts"
          - lib/**
        metadata:
          short-description: "Codex models"
          nested:
            deep: 1
        model: inherit
        flow: [a, b, "c d"]
        ---
        # Body
        Hello
        """
        let fm = FrontMatter.parse(text)
        #expect(fm.hasFrontMatter)
        #expect(fm.parseError == nil)
        #expect(fm.string("name") == "release-check")
        #expect(fm.string("description")?.hasPrefix("Verification discipline for release checks: assign every finding a state (OPEN/BLOCKED), and keep") == true)
        #expect(fm.string("allowed-tools") == "Bash(git add *) Bash(git commit *)")
        #expect(fm.stringList("tools") == ["Read", "Write", "Edit"])
        #expect(fm.bool("disable-model-invocation") == true)
        #expect(fm.stringList("paths") == ["src/**/*.ts", "lib/**"])
        #expect(fm["metadata"]?.mapValue?["short-description"]?.stringValue == "Codex models")
        #expect(fm["metadata"]?.mapValue?["nested"]?.mapValue?["deep"]?.intValue == 1)
        #expect(fm.stringList("flow") == ["a", "b", "c d"])
        #expect(fm.body.contains("# Body"))
    }

    @Test func noFrontMatterWhenMarkerNotFirstLine() {
        let fm = FrontMatter.parse("intro\n---\nname: x\n---\n")
        #expect(!fm.hasFrontMatter)
        #expect(fm.fields.isEmpty)
    }

    @Test func handlesDescriptionsWithColons() {
        let fm = FrontMatter.parse("---\nname: x\ndescription: Use when: the user asks. See https://example.com/a:b\n---\n")
        #expect(fm.string("description") == "Use when: the user asks. See https://example.com/a:b")
    }

    @Test func listOfMaps() {
        let fm = FrontMatter.parse("---\nmcpServers:\n  - playwright:\n      type: stdio\n      command: npx\n  - github\nhooks:\n  PreToolUse:\n    - matcher: Bash\n      hooks:\n        - type: command\n          command: ./x.sh\n---\n")
        let servers = fm["mcpServers"]?.listValue
        #expect(servers?.count == 2)
        #expect(servers?[0].mapValue?["playwright"]?.mapValue?["command"]?.stringValue == "npx")
        #expect(servers?[1].stringValue == "github")
        #expect(fm["hooks"]?.mapValue?["PreToolUse"]?.listValue?.first?.mapValue?["matcher"]?.stringValue == "Bash")
    }

    @Test func listItemsWithTrailingWhitespaceOrCommentsIntroduceNestedBlocks() {
        let text = [
            "---",
            "items:",
            "  -   ",
            "    name: alpha",
            "    role: dev",
            "  - # comment before map",
            "    name: beta",
            "  - # comment before list",
            "    - one",
            "    - two",
            "  - # standalone null item",
            "  - \"#not-a-comment\"",
            "---",
            "Body",
        ].joined(separator: "\n")
        let fm = FrontMatter.parse(text)
        #expect(fm.parseError == nil, "\(fm.parseError ?? "")")
        let items = fm["items"]?.listValue ?? []
        #expect(items.count == 5)
        #expect(items[0].mapValue?["name"]?.stringValue == "alpha")
        #expect(items[0].mapValue?["role"]?.stringValue == "dev")
        #expect(items[1].mapValue?["name"]?.stringValue == "beta")
        #expect(items[2].stringList == ["one", "two"])
        #expect(items[3] == .null)
        #expect(items[4].stringValue == "#not-a-comment")
    }
}

@Suite(.sandboxedWrites)
struct TOMLTests {
    @Test func rawControlCharactersCannotPassTheConfigWriteGate() {
        let forbidden = Array(0x00...0x08) + [0x0B, 0x0C] + Array(0x0E...0x1F) + [0x7F]
        for code in forbidden {
            let control = String(Unicode.Scalar(code)!)
            for text in [
                "value = \"a\(control)b\"\n",
                "value = 'a\(control)b'\n",
                "value = \"\"\"a\(control)b\"\"\"\n",
                "value = '''a\(control)b'''\n",
                "\"a\(control)b\" = 1\n",
                "value = 1 # a\(control)b\n"
            ] {
                #expect(TOMLParser.parse(text).error != nil, "Accepted \(text.debugDescription)")
                #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
            }
        }
    }

    @Test func escapedControlsAndPermittedWhitespaceRemainValidTOML() throws {
        let raw = "a\u{01}\u{7F}\tb"
        let text = "value = \(TOMLEditor.quote(raw))\r\nliteral = 'a\tb'\r\nnotes = \"\"\"first\r\nsecond\tline\"\"\" # comment\tend\r\n"
        try CodexConfigEditor.validate(text)
        let doc = TOMLParser.parse(text)
        #expect(doc["value"]?.string == raw)
        #expect(doc["literal"]?.string == "a\tb")
        #expect(doc["notes"]?.string == "first\nsecond\tline")
    }

    @Test func unicodeKeysRequireQuotesInAssignmentsHeadersAndInlineTables() throws {
        for key in ["café", "日本語", "١"] {
            for text in ["\(key) = 1\n", "[\(key)]\nvalue = 1\n", "env = { \(key) = 1 }\n"] {
                #expect(TOMLParser.parse(text).error != nil, "Accepted \(text)")
                #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
            }
            let quoted = TOMLEditor.quote(key)
            let text = "\(quoted) = 1\n[table.\(quoted)]\nvalue = 2\n"
            try CodexConfigEditor.validate(text)
            let doc = TOMLParser.parse(text)
            #expect(doc[key]?.int == 1)
            #expect(doc.value(at: ["table", key, "value"])?.int == 2)
        }
    }

    @Test func multilineStringsAllowOnlyTwoContentQuotesBesideTheirClosingDelimiter() throws {
        for quote in ["\"", "'"] {
            let opening = String(repeating: quote, count: 3)
            for count in 3...10 {
                let text = "value = \(opening)text\(String(repeating: quote, count: count))\n"
                if count <= 5 {
                    try CodexConfigEditor.validate(text)
                    #expect(TOMLParser.parse(text)["value"]?.string == "text" + String(repeating: quote, count: count - 3))
                } else {
                    #expect(TOMLParser.parse(text).error != nil, "Accepted \(text)")
                    #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
                }
            }
        }
    }

    @Test func tableHeadersCannotChangeAnExistingValuesKind() {
        for text in [
            "[skills.config]\npath = '/a'\n[[skills.config]]\npath = '/b'\n",
            "[[skills.config]]\npath = '/a'\n[skills.config]\nenabled = false\n",
            "skills.config = 1\n[[skills.config]]\npath = '/a'\n",
            "[skills.config.metadata]\nnote = 'keep'\n[[skills.config]]\npath = '/a'\n"
        ] {
            #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
        }
    }

    @Test func inlineTablesCannotOverwriteOrExtendAssignedValues() {
        for text in [
            "env = { A = 'first', A = 'second' }\n",
            "env = { a.b = 1, a.b = 2 }\n",
            "env = { a = 1, a.b = 2 }\n",
            "env = { a.b = 1, a = 2 }\n",
            "env = { a = { b = 1 }, a.c = 2 }\n",
            "env = { A = 'first' }\nenv.B = 'second'\n",
            "env = [{ A = 'first' }]\nenv.B = 'second'\n"
        ] {
            #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
        }
    }

    @Test func validDottedKeysAndNestedArrayTablesRemainEditable() throws {
        let text = """
        env = { a.b = 1, a.c = 2, other = { x = 3 } }
        [[agents]]
        name = 'first'
        [[agents.tasks]]
        id = 1
        [[agents.tasks]]
        id = 2
        [[agents]]
        name = 'second'
        [agents.tasks]
        id = 3
        [[agents]]
        name = 'third'
        [[agents.tasks]]
        id = 4
        """
        try CodexConfigEditor.validate(text)
        let doc = TOMLParser.parse(text)
        #expect(doc.value(at: ["env", "a", "c"])?.int == 2)
        let agents = try #require(doc["agents"]?.array)
        #expect(agents.count == 3)
        #expect(agents[0]["tasks"]?.array?.count == 2)
        #expect(agents[1]["tasks"]?["id"]?.int == 3)
        #expect(agents[2]["tasks"]?.array?.first?["id"]?.int == 4)
    }

    @Test func malformedNumberSpellingsCannotPassTheWriteGate() {
        for literal in ["1__000", "_10", "10_", "01", "-01", "0x_FF", "0b1__0", "0o7_", ".5", "1.", "1.e2", "1e_2"] {
            #expect(throws: FixExecutor.FixError.self) {
                try CodexConfigEditor.validate("[mcp_servers.test]\nstartup_timeout_sec = \(literal)\n")
            }
        }
    }

    @Test func validNumberSpellingsKeepTheirValues() throws {
        for (literal, expected) in [("1_000", 1000.0), ("+10", 10), ("-0", 0), ("0xF_F", 255),
                                    ("0o7_0", 56), ("0b1_0", 2), ("1.2_5", 1.25), ("1e+2", 100),
                                    ("1_0.5e-1", 1.05), ("1e0_2", 100)] {
            let text = "value = \(literal)\n"
            try CodexConfigEditor.validate(text)
            #expect(TOMLParser.parse(text)["value"]?.double == expected)
        }
        for literal in ["inf", "+inf", "-inf", "nan", "+nan", "-nan"] {
            try CodexConfigEditor.validate("value = \(literal)\n")
        }
    }

    @Test func impossibleDatesAndTimesCannotPassTheConfigWriteGate() {
        for literal in ["2026-00-01", "2026-13-01", "2026-01-00", "2026-04-31", "2026-02-29", "1900-02-29",
                        "24:00:00", "12:60:00", "12:34:61", "2026-10-18T25:00Z", "2026-10-18T12:00+24:00",
                        "2026-10-18T12:00-00:60", "２０２６-１０-１８", "١٢:٣٤:٥٦"] {
            let text = "recorded_at = \(literal)\n"
            #expect(TOMLParser.parse(text).error != nil, "Accepted \(literal)")
            #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
        }
    }

    @Test func validCalendarBoundariesAndTOML11TimesRemainReadable() throws {
        for literal in ["0000-01-01", "2000-02-29", "2024-02-29", "2026-04-30", "9999-12-31",
                        "00:00", "23:59:59.123456789", "23:59:60", "2026-10-18T12:34Z",
                        "2026-10-18t12:34:56z", "2026-10-18 12:34:56-00:00", "2026-10-18T12:34+23:59"] {
            let text = "recorded_at = \(literal)\n"
            try CodexConfigEditor.validate(text)
            #expect(TOMLParser.parse(text)["recorded_at"] == .datetime(literal))
        }
    }

    @Test func onlyASCIISpacesAndTabsMaySurroundUnquotedScalars() {
        for whitespace in ["\u{A0}", "\u{2003}", "\u{2028}", "\u{2029}", "\u{3000}"] {
            for literal in ["true", "42", "1.25", "2026-10-18"] {
                #expect(throws: FixExecutor.FixError.self) {
                    try CodexConfigEditor.validate("value = \(literal)\(whitespace)\n")
                }
            }
        }
        #expect(TOMLParser.parse("value = \t42 \t\n")["value"] == .int(42))
        #expect(TOMLParser.parse("value = 'literal\u{A0}space'\n")["value"] == .string("literal\u{A0}space"))
    }

    @Test func invalidStringEscapesCannotPassTheConfigWriteGate() {
        for value in [#""\q""#, #""\u12xz""#, #""\uD800""#, #""\U00110000""#,
                      #""\u123""#, #""""bad\q""""#, #""""bad\  continuation""""#] {
            let text = "model = \(value)\n"
            #expect(TOMLParser.parse(text).error != nil, "Accepted \(text)")
            #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
        }
    }

    @Test func validEscapesAndMultilineContinuationsStillDecode() throws {
        let text = "model = \"\\u0067\\U0001F600\\t\\\\\"\nnotes = \"\"\"first\\  \n  \n second\"\"\"\n"
        try CodexConfigEditor.validate(text)
        let doc = TOMLParser.parse(text)
        #expect(doc["model"]?.string == "g😀\t\\")
        #expect(doc["notes"]?.string == "firstsecond")
    }

    @Test func tableHeadersRequireANewlineBeforeMoreContent() {
        for text in ["[features] enabled = true\n", "[features][skills]\n", "[[skills.config]] path = '/a'\n"] {
            #expect(TOMLParser.parse(text).error != nil, "Accepted \(text)")
            #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate(text) }
        }
        for text in ["[features] # comment\nenabled = true\n", "[[skills.config]]\r\npath = '/a'\r\n", "[features]"] {
            #expect(TOMLParser.parse(text).error == nil)
        }
    }

    @Test func parsesCodexStyleConfig() {
        let text = """
        model = "gpt-6-astra"
        model_reasoning_effort = "xhigh"
        notify = ["/Applications/App.app/Contents/MacOS/Client", "turn-ended"]

        [features]
        rmcp_client = true
        multi_agent = true # trailing comment

        [projects."/Users/x/My Project"]
        trust_level = "trusted"

        [mcp_servers.node_repl]
        args = []
        command = "/usr/bin/node_repl"
        startup_timeout_sec = 120

        [mcp_servers.node_repl.env]
        NODE_REPL_TRUSTED_SERVICES = '{"browser":"/x/y.mjs","sky":"@oai/sky/service"}'
        CODEX_HOME = "/Users/x/.codex"

        [mcp_servers.remote]
        url = "https://developers.openai.com/mcp"
        enabled = false
        http_headers = { "X-Api" = "1", Other = "2" }

        [[skills.config]]
        path = "/a/SKILL.md"
        enabled = false

        [[skills.config]]
        path = "/b/SKILL.md"
        enabled = true

        [hooks.state."/Users/x/.codex/hooks.json:pre_tool_use:0:0"]
        trusted_hash = "sha256:abc"
        multi = \"\"\"
        line1
        line2\"\"\"
        """
        let doc = TOMLParser.parse(text)
        #expect(doc.error == nil, "error: \(doc.error ?? "")")
        #expect(doc["model"]?.string == "gpt-6-astra")
        #expect(doc["notify"]?.stringArray?.count == 2)
        #expect(doc.value(at: ["features", "multi_agent"])?.bool == true)
        #expect(doc.value(at: ["projects", "/Users/x/My Project", "trust_level"])?.string == "trusted")
        #expect(doc.value(at: ["mcp_servers", "node_repl", "startup_timeout_sec"])?.int == 120)
        #expect(doc.value(at: ["mcp_servers", "node_repl", "env", "NODE_REPL_TRUSTED_SERVICES"])?.string?.hasPrefix("{\"browser\"") == true)
        #expect(doc.value(at: ["mcp_servers", "remote", "enabled"])?.bool == false)
        #expect(doc.value(at: ["mcp_servers", "remote", "http_headers", "X-Api"])?.string == "1")
        let skills = doc.value(at: ["skills", "config"])?.array
        #expect(skills?.count == 2)
        #expect(skills?[0].table?["enabled"]?.bool == false)
        #expect(doc.value(at: ["hooks", "state", "/Users/x/.codex/hooks.json:pre_tool_use:0:0", "trusted_hash"])?.string == "sha256:abc")
        #expect(doc.value(at: ["hooks", "state", "/Users/x/.codex/hooks.json:pre_tool_use:0:0", "multi"])?.string == "line1\nline2")
        #expect(doc.headers.contains { $0.path == ["skills", "config"] && $0.isArray })
    }

    @Test func editorSetsKeyPreservingComments() {
        let text = "# top\n[mcp_servers.a]\ncommand = \"x\" # keep\n\n[mcp_servers.b]\nurl = \"u\"\n"
        let out = TOMLEditor.set(key: "enabled", valueLiteral: "false", inTable: "mcp_servers.a", text: text)
        #expect(out.contains("# top"))
        #expect(out.contains("[mcp_servers.a]\ncommand = \"x\" # keep\nenabled = false\n"))
        let out2 = TOMLEditor.set(key: "enabled", valueLiteral: "true", inTable: "mcp_servers.a", text: out)
        #expect(out2.contains("enabled = true"))
        #expect(!out2.contains("enabled = false"))
        let out3 = TOMLEditor.set(key: "enabled", valueLiteral: "false", inTable: "mcp_servers.c", text: out2)
        #expect(out3.hasSuffix("[mcp_servers.c]\nenabled = false\n"))
    }

    @Test func editorAppendsAndRemovesArrayTables() {
        let base = "model = \"m\"\n"
        let added = TOMLEditor.appendArrayTable("skills.config", entries: [("path", TOMLEditor.quote("/a/SKILL.md")), ("enabled", "false")], text: base)
        #expect(TOMLParser.parse(added).value(at: ["skills", "config"])?.array?.count == 1)
        let removed = TOMLEditor.removeArrayTable("skills.config", whereKey: "path", equals: TOMLEditor.quote("/a/SKILL.md"), text: added)
        #expect(TOMLParser.parse(removed).value(at: ["skills", "config"]) == nil)
        #expect(removed.contains("model = \"m\""))
    }
}

@Suite(.sandboxedWrites)
struct JSONCTests {
    @Test(arguments: ["// \"\n", "/* \" */\n", "// \"\r\n"])
    func commentsCannotHideExcessiveNesting(_ comment: String) throws {
        let depth = JSONC.maxDepth + 1
        let text = comment + String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
        let file = TestSandbox.tempDirectory("jsonc-comment-depth").appending(path: "config.jsonc")
        try Data(text.utf8).write(to: file)

        #expect(JSONC.parse(Data(text.utf8)) == nil)
        #expect(JSONC.validationError(at: file)?.contains("nested more than") == true)

        // Quotes in ordinary comments remain valid, including at the supported depth limit.
        let valid = comment + String(repeating: "[", count: JSONC.maxDepth) + "0"
            + String(repeating: "]", count: JSONC.maxDepth)
        try Data(valid.utf8).write(to: file)
        #expect(JSONC.parse(Data(valid.utf8)) != nil)
        #expect(JSONC.validationError(at: file) == nil)
    }

    /// The quote in the comment flipped the raw scan's idea of what is inside a string, so it counted the brackets in
    /// `"<70 × [>"` and called a valid settings file "nested more than 64 levels deep".
    @Test func aQuoteInACommentDoesNotMakeAValidFileTooDeep() throws {
        let text = "// 12\" display\n{\"pattern\": \"<70 × " + String(repeating: "[", count: JSONC.maxDepth + 1) + ">\"}"
        let file = TestSandbox.tempDirectory("jsonc-comment-quote").appending(path: "settings.json")
        try Data(text.utf8).write(to: file)
        #expect((JSONC.parse(Data(text.utf8)) as? [String: Any])?["pattern"] as? String == "<70 × " + String(repeating: "[", count: JSONC.maxDepth + 1) + ">")
        #expect(JSONC.validationError(at: file) == nil)
    }

    @Test func commentsAndTrailingCommasWorkWithEveryLineEnding() throws {
        for newline in ["\n", "\r\n", "\r"] {
            let text = ["// settings", "{", "\"enabled\": true, // keep reading", "\"args\": [1, 2,", "],", "}"].joined(separator: newline)
            let obj = try #require(JSONC.parse(Data(text.utf8)) as? [String: Any])
            #expect(obj.bool("enabled") == true)
            #expect(obj["args"] as? [Int] == [1, 2])
        }
    }

    @Test func commentsCannotJoinTokensOrHideUnterminatedInput() {
        for text in [#"{"n": 1/* comment */2}"#, #"{"enabled": tr/* comment */ue}"#, #"{"a": 1} /* unfinished"#] {
            #expect(JSONC.parse(Data(text.utf8)) == nil, "Accepted invalid JSONC: \(text)")
        }
    }

    @Test func stripsCommentsAndTrailingCommas() {
        let text = """
        // header comment
        {
          "a": 1, /* inline */
          "url": "http://x/y", // not a comment
          "list": [1, 2, ],
        }
        """
        let obj = JSONC.parse(Data(text.utf8)) as? [String: Any]
        #expect(obj?["a"] as? Int == 1)
        #expect(obj?["url"] as? String == "http://x/y")
        #expect((obj?["list"] as? [Int]) == [1, 2])
    }
}

@Suite(.sandboxedWrites)
struct TokenEstimatorTests {
    @Test func proseEstimateIsSane() {
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 100)
        let t = TokenEstimator.estimate(text)
        // ~10 tokens per sentence in practice
        #expect(t > 800 && t < 1400)
    }

    @Test func cjkCountsRoughlyPerCharacter() {
        let t = TokenEstimator.estimate("构建缓存复用与发布完整性校验说明文")
        #expect(t >= 15 && t <= 25)
    }
}

@Suite(.sandboxedWrites)
struct PricingTests {
    @Test func opus5CostMatchesRecordedCost() {
        // Values recorded by Claude Code for one project on this machine (lastModelUsage).
        let c = Pricing.cost(model: "claude-opus-5[1m]", input: 366, output: 192652, cacheRead: 30_634_487, cacheWrite5m: 0, cacheWrite1h: 330_115)
        #expect(c != nil)
        #expect(abs((c ?? 0) - 23.4365) < 0.05)
    }

    @Test func unknownModelIsNil() {
        #expect(Pricing.price(for: "totally-unknown-model") == nil)
    }
}
