import Foundation

// MARK: - Find what was said (T83)
//
// Sessions search answered "which session was it where…" only when the words were in a session's title, its
// project path or its first prompt. This reads the transcripts themselves, when asked: a scan of the files the
// table lists, newest session first, for what was typed — in what the person wrote and what the agent replied,
// and behind a switch in tool calls and their output.
//
// Nothing is indexed, cached or copied. A scan reads each file once through a fixed buffer and keeps only the
// passages it shows; closing the search forgets them. The cost of that choice is a scan per question, so the
// scan is built to be cheap:
//
// 1. A line that cannot hold a passage for this question — tool output while only prompts and replies are asked
//    for, Codex's second copy of every command — is recognised by its first bytes and never tested
//    (`lineMayMatter`). That is most of a transcript: nine tenths of a Codex rollout's bytes, two thirds of
//    Claude Code's.
// 2. The rest is tested as it sits on disk, before anything is parsed (`BytePattern` in `.transcript` mode):
//    ASCII letters in either case, the JSON-escaped forms of a quote, a backslash and a line break, and
//    non-ASCII text both raw and `\uXXXX`-escaped.
// 3. Only a line that passes is parsed, and only the parts of it that are speech are kept (`claudeSegments`,
//    `codexSegments`, `antigravitySegments`).
// 4. The match is then confirmed on the decoded text (`.text` mode), which is where the snippet is cut. A hit in
//    a key name, a base64 image, a file path in metadata or a system prompt passes step 2 and stops here.
//
// Measured with `swiftc -O` on this Mac's own 3,912 transcripts (13.45 GB, the largest 426 MB; ten cores, files
// cached): the worst question there is, "the", takes 2–3 s over prompts and replies and about 12 s with tool
// calls and output, with the first match inside 0.4 s even reading the largest files first, at a peak of 176 MB
// and 265 MB resident; a rare word takes 2 s either way, which is the cost of passing 13 GB through `read`. An
// independent reading of the same rules, written in Python, counted the same passages in every transcript that
// was not being written to while the two ran — for "the" in both modes and for a question holding quotes and a
// space.
//
// The pure half — patterns, snippets, the per-agent record shapes, the summary — takes bytes and values and is
// what the tests call. The half that reads files is `scanLines`, `search` and `scan`.

enum TranscriptSearch {
    /// Shorter than this is not offered: one character matches nearly every transcript and answers nothing.
    static let minimumQueryLength = 2
    /// A pasted paragraph is not a search. The pattern is one unit per character and is matched recursively.
    static let maximumQueryLength = 200

    /// What a scan may hold on to, and how much of a file it will take in at once.
    struct Limits: Sendable, Equatable {
        /// Passages kept per session; the rest are counted (`SessionResult.total`), not kept.
        var passagesPerSession = 20
        /// Passages kept across the whole search. Past it a session keeps its count and gives its passages up;
        /// they are read again when that session is selected (`TranscriptSearchController.detail`).
        var passagesOverall = 4_000
        /// One read. The buffer holds this much plus the line in progress.
        var chunkBytes = 1 << 20
        /// A record longer than this is skipped rather than buffered. The longest line on the Mac this was
        /// written on is 25 MB (one tool result holding a file); 256 MB bounds the buffer without ever meeting one.
        /// Decimal, like the next one, because the ⓘ prints it the way Finder prints a size.
        var maxLineBytes = 256_000_000
        /// How far into a Codex rollout to look for a user-turn event before deciding it has none. See `codexHasUserEvents`.
        var userEventProbeBytes = 8 << 20
        /// Matches counted inside one message before the count stops. The pane prints it as "99+".
        var occurrencesPerMessage = 100

        static let standard = Limits()
    }
}

// MARK: - The pattern

extension TranscriptSearch {
    /// What was typed, as something that can be found in bytes: a sequence of units, each either one of a few
    /// literal byte strings or a run of whitespace.
    ///
    /// One engine for both passes. In `.transcript` mode a unit's alternatives are the ways a JSON writer may
    /// have put that character on disk; in `.text` mode they are the character's own UTF-8. Either way a letter
    /// carries its other case and both of its Unicode normal forms, so "café" finds "CAFÉ" and a decomposed "é".
    ///
    /// A space in the query is a run of whitespace, not one space: the snippet shows a line break as a space,
    /// and text copied from one has to find the place it came from.
    struct BytePattern: Sendable {
        enum Mode: Sendable { case transcript, text }

        enum Unit: Equatable, Sendable {
            case oneOf([[UInt8]])
            case whitespace
            /// JSON permits zero or more of these bytes around its colon; they are not message text.
            case jsonWhitespace
        }

        let units: [Unit]
        private let program: Program

        /// `text` is the normalised query: no leading or trailing whitespace, single spaces between words.
        init(_ text: String, mode: Mode) {
            var units: [Unit] = []
            let characters = Array(text)
            var index = 0
            while index < characters.count {
                let character = characters[index]
                index += 1
                if character == " " { units.append(.whitespace); continue }
                // Two s's typed in either case are also a ß: "STRASSE" finds "Straße".
                if character == "s" || character == "S", index < characters.count, characters[index] == "s" || characters[index] == "S" {
                    index += 1
                    units.append(.oneOf(Self.alternatives(for: "ß", mode: mode)))
                    continue
                }
                units.append(.oneOf(Self.alternatives(for: character, mode: mode)))
            }
            self.init(units: units, whitespace: Self.whitespaceTokens(mode))
        }

        /// One unit with the given literals: for a structural needle such as `"type":"UserMessage"`.
        init(literals: [String]) {
            self.init(units: [.oneOf(literals.map { Array($0.utf8) })], whitespace: [])
        }

        /// A known ASCII field and its string tags, without assuming a JSON writer omits colon spacing.
        init(jsonStringKey key: String, values: [String]) {
            self.init(units: [.oneOf([Array("\"\(key)\"".utf8)]), .jsonWhitespace,
                              .oneOf([[UInt8(ascii: ":")]]), .jsonWhitespace,
                              .oneOf(values.map { Array("\"\($0)\"".utf8) })], whitespace: [])
        }

        private init(units: [Unit], whitespace: [[UInt8]]) {
            self.units = units
            self.program = Program(units: units, whitespace: whitespace)
        }

        /// The first match at or after `start`, as offsets into `bytes`.
        func firstMatch(in bytes: UnsafeBufferPointer<UInt8>, from start: Int = 0) -> Range<Int>? {
            guard let base = bytes.baseAddress else { return nil }
            return program.search(base, bytes.count, from: start)
        }

        func firstMatch(in data: Data) -> Range<Int>? {
            data.withUnsafeBytes { raw in firstMatch(in: raw.bindMemory(to: UInt8.self)) }
        }

        func matches(_ data: Data) -> Bool { firstMatch(in: data) != nil }

        // MARK: What a character may look like

        /// Every scalar `Character.isWhitespace` holds to be whitespace — the rule `Query.normalized` splits the
        /// query on and `collapsed` draws as one space. A narrower list (space, tab, line breaks, no-break and
        /// ideographic space) drew "32 GB" written with macOS's narrow no-break space as "32 GB" and could not find
        /// it (review, 2026-10-04).
        static let whitespaceScalars: [Unicode.Scalar] = ([0x20, 0x0A, 0x09, 0x0D, 0x0B, 0x0C, 0x85, 0xA0, 0x1680]
            + Array(0x2000...0x200A) + [0x2028, 0x2029, 0x202F, 0x205F, 0x3000]).compactMap(Unicode.Scalar.init)

        /// Whitespace as it can stand between two words. In a transcript a line break inside a string is the two
        /// bytes `\n`, and four of them (`\\n`) inside the JSON a Codex tool call carries as a string; any other
        /// whitespace is written raw, or as `\uXXXX` by a writer that keeps its output ASCII.
        static func whitespaceTokens(_ mode: Mode) -> [[UInt8]] {
            var out: [[UInt8]] = []
            func add(_ text: String) { let bytes = Array(text.utf8); if !out.contains(bytes) { out.append(bytes) } }
            func addEscape(_ text: String) { add(text); add("\\" + text) }
            for scalar in whitespaceScalars {
                switch mode {
                case .text:
                    add(String(scalar))
                case .transcript:
                    let short: [UInt32: String] = [0x0A: "n", 0x09: "t", 0x0D: "r", 0x0C: "f"]
                    let lower = String(format: "u%04x", scalar.value), upper = String(format: "u%04X", scalar.value)
                    if scalar.value == 0x20 { add(" ") }
                    else if let letter = short[scalar.value] { addEscape("\\" + letter) }
                    else if scalar.value >= 0x20 { add(String(scalar)) }
                    // Unicode escapes are valid for every whitespace scalar, including ASCII space and
                    // control characters that a writer could also represent with a short escape.
                    addEscape("\\" + lower); addEscape("\\" + upper)
                }
            }
            return out
        }

        static func alternatives(for character: Character, mode: Mode) -> [[UInt8]] {
            // As typed first: it is the likeliest, and the matcher tries alternatives in order.
            //
            // Told apart by their bytes, never as strings: to Swift "é" and "e" + U+0301 are equal, and comparing
            // the forms as strings dropped the decomposed one as a duplicate of the first.
            let typed = String(character)
            var out: [[UInt8]] = []
            func add(_ bytes: [UInt8]) { if !bytes.isEmpty, !out.contains(bytes) { out.append(bytes) } }
            // Case folding as well as both cases: "ΟΔΟΣ" has to find "οδος", whose last letter folds to σ but is never
            // what Σ lowercases to, and "ß" folds to "ss" (review, 2026-10-04).
            var variants = [typed, typed.lowercased(), typed.uppercased(), typed.folding(options: .caseInsensitive, locale: nil)]
            if variants.contains("σ") { variants.append("ς") }
            if variants.contains("ss") { variants += ["ß", "ẞ", "SS", "Ss", "sS"] }
            for variant in variants {
                for form in [variant.precomposedStringWithCanonicalMapping, variant.decomposedStringWithCanonicalMapping] {
                    switch mode {
                    case .text: add(Array(form.utf8))
                    case .transcript: for spelling in Self.transcriptSpellings(of: form) { add(spelling) }
                    }
                }
            }
            return out
        }

        /// The ways a JSON writer may have written `form` inside a string.
        ///
        /// - As every agent here writes it: a quote and a backslash escaped, everything else raw UTF-8 (Claude
        ///   Code through `JSON.stringify`, Codex through `serde_json`, Antigravity through Go's `encoding/json`).
        /// - Escaped once more, for the JSON a Codex `function_call` carries as its `arguments` string.
        /// - `\uXXXX` for non-ASCII, in either hex case, for a writer that keeps its output ASCII (Python's
        ///   `json.dumps` default), and for `<`, `>`, `&` and `'`, which HTML-safe encoders escape.
        /// - `\/` for a solidus.
        static func transcriptSpellings(of form: String) -> [[UInt8]] {
            var plain: [UInt8] = [], doubled: [UInt8] = [], asciiLower: [UInt8] = [], asciiUpper: [UInt8] = []
            var special = false, nonASCII = false
            for scalar in form.unicodeScalars {
                let utf8 = Array(String(scalar).utf8)
                switch scalar {
                case "\"":
                    special = true
                    plain += Array("\\\"".utf8); doubled += Array("\\\\\\\"".utf8)
                    asciiLower += Array("\\u0022".utf8); asciiUpper += Array("\\u0022".utf8)
                case "\\":
                    special = true
                    plain += Array("\\\\".utf8); doubled += Array("\\\\\\\\".utf8)
                    asciiLower += Array("\\u005c".utf8); asciiUpper += Array("\\u005C".utf8)
                case "/":
                    special = true
                    plain += utf8; doubled += utf8
                    asciiLower += Array("\\/".utf8); asciiUpper += Array("\\/".utf8)
                case "<", ">", "&", "'":
                    special = true
                    plain += utf8; doubled += utf8
                    asciiLower += Self.escape(scalar, upper: false); asciiUpper += Self.escape(scalar, upper: true)
                default:
                    if scalar.value < 0x20 || scalar.value == 0x7F {
                        special = true
                        plain += Self.escape(scalar, upper: false); doubled += Self.escape(scalar, upper: false)
                        asciiLower += Self.escape(scalar, upper: false); asciiUpper += Self.escape(scalar, upper: true)
                    } else if scalar.isASCII {
                        plain += utf8; doubled += utf8; asciiLower += utf8; asciiUpper += utf8
                    } else {
                        nonASCII = true
                        plain += utf8; doubled += utf8
                        asciiLower += Self.escape(scalar, upper: false); asciiUpper += Self.escape(scalar, upper: true)
                    }
                }
            }
            var out = [plain]
            if special, doubled != plain { out.append(doubled) }
            if special || nonASCII {
                if asciiLower != plain { out.append(asciiLower) }
                if asciiUpper != asciiLower { out.append(asciiUpper) }
                // A tool's arguments may already contain JSON Unicode escapes before the rollout encodes
                // that JSON as a string. Those backslashes are escaped a second time, just as quotes are.
                for spelling in [asciiLower, asciiUpper] {
                    let nested = spelling.flatMap { $0 == 0x5C ? [$0, $0] : [$0] }
                    if !out.contains(nested) { out.append(nested) }
                }
            }
            return out
        }

        /// `\uXXXX`, as UTF-16 code units: a scalar outside the BMP is a surrogate pair.
        private static func escape(_ scalar: Unicode.Scalar, upper: Bool) -> [UInt8] {
            var out: [UInt8] = []
            for unit in String(scalar).utf16 {
                out += Array(String(format: upper ? "\\u%04X" : "\\u%04x", unit).utf8)
            }
            return out
        }

        // MARK: The matcher

        /// The units flattened into four tables behind raw pointers, so the scan below indexes memory instead of
        /// arrays of arrays. Written once in `init` and only read afterwards, which is what makes it shareable.
        private final class Program: @unchecked Sendable {
            /// Bytes a match can begin with: the scan tests one byte per position against this and nothing else.
            private let starts: UnsafeMutablePointer<Bool>
            private let blob: UnsafeMutablePointer<UInt8>
            private let altOffset: UnsafeMutablePointer<Int>
            private let altLength: UnsafeMutablePointer<Int>
            /// Per unit: its first alternative and how many it has. -1 is message whitespace, -2 JSON spacing.
            private let unitFirst: UnsafeMutablePointer<Int>
            private let unitCount: UnsafeMutablePointer<Int>
            private let units: Int
            private let alts: Int
            private let spaceFirst: Int
            private let spaceCount: Int
            private let minLength: Int

            init(units: [Unit], whitespace: [[UInt8]]) {
                var all: [[UInt8]] = []
                var first: [Int] = [], count: [Int] = []
                var minLength = 0
                for unit in units {
                    switch unit {
                    case .oneOf(let options):
                        first.append(all.count); count.append(options.count)
                        all += options
                        minLength += options.map(\.count).min() ?? 0
                    case .whitespace:
                        first.append(0); count.append(-1)
                        minLength += 1
                    case .jsonWhitespace:
                        first.append(0); count.append(-2)
                    }
                }
                spaceFirst = all.count
                spaceCount = whitespace.count
                all += whitespace
                self.units = units.count
                self.alts = all.count
                self.minLength = max(1, minLength)

                starts = .allocate(capacity: 256)
                starts.initialize(repeating: false, count: 256)
                if case .oneOf(let options)? = units.first {
                    for option in options { if let byte = option.first { starts[Int(byte)] = true } }
                }
                let total = all.reduce(0) { $0 + $1.count }
                blob = .allocate(capacity: max(1, total))
                altOffset = .allocate(capacity: max(1, all.count))
                altLength = .allocate(capacity: max(1, all.count))
                var cursor = 0
                for (index, bytes) in all.enumerated() {
                    altOffset[index] = cursor
                    altLength[index] = bytes.count
                    for byte in bytes { blob[cursor] = byte; cursor += 1 }
                }
                unitFirst = .allocate(capacity: max(1, units.count))
                unitCount = .allocate(capacity: max(1, units.count))
                for index in units.indices { unitFirst[index] = first[index]; unitCount[index] = count[index] }
            }

            deinit {
                starts.deallocate(); blob.deallocate(); altOffset.deallocate(); altLength.deallocate()
                unitFirst.deallocate(); unitCount.deallocate()
            }

            func search(_ base: UnsafePointer<UInt8>, _ n: Int, from start: Int) -> Range<Int>? {
                guard units > 0 else { return nil }
                let last = n - minLength
                var i = max(0, start)
                // Failed (unit, position) pairs after a whitespace run: what follows a run does not depend on where
                // the match began, so each is tried once. Without it a query of several "space, backslash" pairs
                // against a long run of literal `\n` backtracked for minutes (review, 2026-10-04).
                var failed: Set<Int>? = nil
                while i <= last {
                    if starts[Int(base[i])] {
                        let end = match(0, i, base, n, &failed)
                        if end >= 0 { return i..<end }
                    }
                    i &+= 1
                }
                return nil
            }

            @inline(__always)
            private func length(of alt: Int, at p: Int, _ base: UnsafePointer<UInt8>, _ n: Int) -> Int {
                let len = altLength[alt]
                if p + len > n { return -1 }
                let offset = altOffset[alt]
                var k = 0
                while k < len {
                    if base[p + k] != blob[offset + k] { return -1 }
                    k &+= 1
                }
                return len
            }

            /// Where a match of units `u…` starting at `p` ends, or -1. As deep as the query is long.
            private func match(_ u: Int, _ p: Int, _ base: UnsafePointer<UInt8>, _ n: Int, _ failed: inout Set<Int>?) -> Int {
                if u == units { return p }
                let count = unitCount[u]
                if count >= 0 {
                    let first = unitFirst[u]
                    var alt = first
                    while alt < first + count {
                        let len = length(of: alt, at: p, base, n)
                        if len >= 0 {
                            let end = match(u + 1, p + len, base, n, &failed)
                            if end >= 0 { return end }
                        }
                        alt &+= 1
                    }
                    return -1
                }
                if count == -2 {
                    var q = p
                    while q < n, base[q] == 0x20 || base[q] == 0x09 || base[q] == 0x0A || base[q] == 0x0D { q += 1 }
                    return match(u + 1, q, base, n, &failed)
                }
                // A run of whitespace: one token or more. The run is taken as far as it goes, except that it may
                // also stop in front of a token that begins with a backslash — in a transcript `\\n` is either a
                // line break inside nested JSON or an escaped backslash followed by the letter n ("C:\new"), and
                // only what comes next in the query can say which.
                // Only once a run has stopped early is there anything to remember; most searches never allocate.
                func after(_ q: Int) -> Int {
                    let key = q &* units &+ u
                    if failed?.contains(key) == true { return -1 }
                    let end = match(u + 1, q, base, n, &failed)
                    if end < 0 { failed?.insert(key) }
                    return end
                }
                var q = p
                var consumed = false
                while true {
                    var len = -1
                    var token = spaceFirst
                    while token < spaceFirst + spaceCount {
                        len = length(of: token, at: q, base, n)
                        if len >= 0 { break }
                        token &+= 1
                    }
                    if len < 0 { break }
                    if consumed, base[q] == 0x5C {
                        if failed == nil { failed = [] }
                        let end = after(q)
                        if end >= 0 { return end }
                    }
                    q += len
                    consumed = true
                }
                return consumed ? after(q) : -1
            }
        }
    }

    /// One question: the words, whether tool calls and their output are in scope, and the two compiled patterns.
    struct Query: Sendable, Equatable {
        /// As the strip quotes it: trimmed, with every run of whitespace a single space.
        let text: String
        let includeTools: Bool
        let transcript: BytePattern
        let decoded: BytePattern
        /// The query's longest word, as it may sit on disk: what decides that a line is parsed at all. Not the whole
        /// query, because a passage can be joined from pieces that are apart on disk — a slash command's name and its
        /// arguments, a tool call's inputs, a result's text blocks — and a query spanning the join, copied from the
        /// snippet that shows it, was in no line's bytes: "/plan move the flock" found nothing, and the search said
        /// that no prompt mentioned it. Every line kept is still matched whole on its decoded text (`decoded`).
        let transcriptAnchor: BytePattern

        /// Nil for fewer than `minimumQueryLength` characters once the whitespace around them is gone, or more than
        /// `maximumQueryLength`.
        init?(_ typed: String, includeTools: Bool = false) {
            let text = Self.normalized(typed)
            guard text.count >= TranscriptSearch.minimumQueryLength, text.count <= TranscriptSearch.maximumQueryLength else { return nil }
            self.text = text
            self.includeTools = includeTools
            self.transcript = BytePattern(text, mode: .transcript)
            self.decoded = BytePattern(text, mode: .text)
            let words: [Substring] = text.split(separator: " " as Character)
            let longest = words.max(by: { $0.count < $1.count }).map { String($0) } ?? text
            self.transcriptAnchor = BytePattern(longest, mode: .transcript)
        }

        /// The words, single-spaced. This is also the test for "the field no longer says what was searched".
        ///
        /// Whole, however long: cut to `maximumQueryLength` here, a pasted passage was searched for its first 200
        /// characters — mid-word, with no word of it said — the field's "Use up to 200 characters" never showed, and
        /// typing past the cut did not end the search the field no longer described. `init` refuses the long one.
        static func normalized(_ typed: String) -> String {
            typed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        static func == (a: Query, b: Query) -> Bool { a.text == b.text && a.includeTools == b.includeTools }
    }
}

// MARK: - Passages

extension TranscriptSearch {
    /// Who a passage belongs to. `you` is whoever prompted the session: the person, or for a spawned run the
    /// session that spawned it — the label is chosen where it is drawn, from the record.
    enum Speaker: Sendable, Hashable {
        case you
        case agent
        /// The tool the agent called, by the name the agent used.
        case toolCall(String)
        /// What a tool returned. The name is only known where the record carries it (Antigravity names the step);
        /// Claude Code and Codex name the tool on the call, and the result refers to it by an id on another line.
        case toolOutput(String?)

        var isTool: Bool {
            switch self { case .toolCall, .toolOutput: true; case .you, .agent: false }
        }
    }

    /// The match and the words around it, already single-spaced.
    struct Snippet: Sendable, Hashable {
        var before: String
        var match: String
        var after: String
        /// True where the message went on beyond what is shown.
        var clippedStart: Bool
        var clippedEnd: Bool

        var text: String { (clippedStart ? "…" : "") + before + match + after + (clippedEnd ? "…" : "") }
    }

    /// One prompt, reply, tool call or tool result that holds the words.
    struct Passage: Sendable, Hashable, Identifiable {
        /// Its place in the order the scan met it; unique inside one session's result.
        var id: Int
        var speaker: Speaker
        /// When the record says it was written. Nil where the record carries no time.
        var at: Date?
        var snippet: Snippet
        /// Matches in this message, the one shown included. Stops counting at `Limits.occurrencesPerMessage`.
        var occurrences: Int
    }

    /// The first match of `query` in `text` and how many there are, counting up to `limit`.
    ///
    /// A match is whole characters. The pattern works on bytes and can stop between a letter and the accent
    /// combined with it, so "cafe" met a decomposed "café" and found it — while the same word written precomposed
    /// was not found, and the search says it does not ignore accents. A match that begins or ends inside a
    /// character is not one.
    static func find(_ query: Query, in text: String, limit: Int = Limits.standard.occurrencesPerMessage)
        -> (range: Range<String.Index>, count: Int, text: String)? {
        // JSONSerialization hands back bridged strings; the pattern wants UTF-8 it can point at.
        var native = text
        native.makeContiguousUTF8()
        let utf8 = native.utf8
        func whole(_ offsets: Range<Int>) -> Range<String.Index>? {
            let lower = utf8.index(utf8.startIndex, offsetBy: offsets.lowerBound)
            let upper = utf8.index(utf8.startIndex, offsetBy: offsets.upperBound)
            guard let start = lower.samePosition(in: native) else { return nil }
            if let end = upper.samePosition(in: native) { return start..<end }
            return wholeEnd(of: upper, in: native).map { start..<$0 }
        }
        let found = native.utf8.withContiguousStorageIfAvailable { bytes -> (Range<String.Index>, Int)? in
            var first: Range<String.Index>?
            var count = 0
            var from = 0
            while count < limit, let next = query.decoded.firstMatch(in: bytes, from: from) {
                from = max(next.upperBound, next.lowerBound + 1)
                guard let range = whole(next) else {
                    // Inside a character: try again one byte on, where a whole match may still start.
                    from = next.lowerBound + 1
                    continue
                }
                if first == nil { first = range }
                count += 1
            }
            return first.map { ($0, count) }
        }
        guard let (range, count) = found ?? nil else { return nil }
        return (range, count, native)
    }

    /// Where a match that stops inside a character may end: after that whole character, when the scalars it took
    /// are how the character's composed form begins. A Devanagari vowel sign has no precomposed form, so "बात"
    /// ends inside "बातें" and is a word there; "cafe" ends inside a decomposed "café", whose composed form begins
    /// with "é", and is not (review, 2026-10-04).
    static func wholeEnd(of upper: String.Index, in text: String) -> String.Index? {
        let scalars = text.unicodeScalars
        guard let inside = upper.samePosition(in: scalars) else { return nil }
        var start = inside
        while start > scalars.startIndex, start.samePosition(in: text) == nil { start = scalars.index(before: start) }
        guard let characterStart = start.samePosition(in: text), characterStart < text.endIndex else { return nil }
        let characterEnd = text.index(after: characterStart)
        let taken = Array(scalars[start..<inside])
        let composed = Array(String(text[characterStart..<characterEnd]).precomposedStringWithCanonicalMapping.unicodeScalars)
        guard composed.count > taken.count, Array(composed.prefix(taken.count)) == taken else { return nil }
        return characterEnd
    }

    /// The words around a match: up to `lead` characters before and `tail` after, opened and closed on a word
    /// where there is one nearby, with every run of whitespace drawn as one space.
    static func snippet(of text: String, around match: Range<String.Index>, lead: Int = 70, tail: Int = 150) -> Snippet {
        var start = text.index(match.lowerBound, offsetBy: -lead, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(match.upperBound, offsetBy: tail, limitedBy: text.endIndex) ?? text.endIndex
        // Nothing but whitespace beyond the window is not "more text".
        var probe = start
        while probe > text.startIndex, text[text.index(before: probe)].isWhitespace { probe = text.index(before: probe) }
        let clippedStart = probe > text.startIndex
        probe = end
        while probe < text.endIndex, text[probe].isWhitespace { probe = text.index(after: probe) }
        let clippedEnd = probe < text.endIndex
        // Half a word at either edge reads as a typo. Step in to the nearest space when one is close; text
        // without spaces (CJK, a long path) is left where the window fell.
        let slack = 16
        if clippedStart {
            var cursor = start, steps = 0
            while cursor < match.lowerBound, steps < slack {
                if text[cursor].isWhitespace { start = text.index(after: cursor); break }
                cursor = text.index(after: cursor); steps += 1
            }
        }
        if clippedEnd {
            var cursor = end, steps = 0
            while cursor > match.upperBound, steps < slack {
                let previous = text.index(before: cursor)
                if text[previous].isWhitespace { end = previous; break }
                cursor = previous; steps += 1
            }
        }
        var before = collapsed(text[start..<match.lowerBound])
        var after = collapsed(text[match.upperBound..<end])
        while before.first == " " { before.removeFirst() }
        while after.last == " " { after.removeLast() }
        return Snippet(before: before, match: collapsed(text[match]), after: after,
                       clippedStart: clippedStart, clippedEnd: clippedEnd)
    }

    /// Every run of whitespace — spaces, tabs, line breaks — as a single space.
    static func collapsed(_ text: Substring) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var inRun = false
        for character in text {
            if character.isWhitespace {
                if !inRun { out.append(" ") }
                inRun = true
            } else {
                out.append(character)
                inRun = false
            }
        }
        return out
    }
}

// MARK: - What each agent's records say

extension TranscriptSearch {
    /// A piece of text someone said, as one record carries it.
    struct Segment: Sendable, Equatable {
        var speaker: Speaker
        var text: String
        /// The record's own timestamp, as written. Parsed only for a passage that is kept: an ISO 8601 parse per
        /// record is most of what a scan for a common word would otherwise spend, and all but twenty are dropped.
        var stamp: String? = nil
        var at: Date? = nil
        /// Codex goals have no event twin. They remain prompts even when other turns have events.
        var family: Family = .items

        enum Family: Sendable { case items, events, goal }
    }

    private static func needle(_ s: String) -> [UInt8] { Array(s.utf8) }

    /// Most agent records are compact JSON. Keep the existing literal scan on that path and try the
    /// whitespace-tolerant matcher only when no compact tag was found.
    private struct JSONStringTag: Sendable {
        let compact: [[UInt8]]
        let flexible: BytePattern

        init(key: String, values: [String]) {
            compact = values.map { Array("\"\(key)\":\"\($0)\"".utf8) }
            flexible = BytePattern(jsonStringKey: key, values: values)
        }

        func matches(_ line: Data) -> Bool {
            compact.contains { JSONL.contains(line, $0) } || flexible.matches(line)
        }

        func firstMatch(in bytes: UnsafeBufferPointer<UInt8>) -> Range<Int>? { flexible.firstMatch(in: bytes) }
    }

    // MARK: Claude Code

    private static let claudeUser = JSONStringTag(key: "type", values: ["user"])
    private static let claudeAssistant = JSONStringTag(key: "type", values: ["assistant"])
    private static let claudeMessage = JSONStringTag(key: "type", values: ["message"])
    private static let claudeQueued = JSONStringTag(key: "type", values: ["queued_command"])
    private static let claudeToolResult = needle("\"tool_use_id\"")
    static let claudeHeadBytes = 2_048

    /// Incremental structural scanner for Claude Code `user` lines containing `tool_use_id`.
    /// Only direct `message.content` array blocks count: MCP tool results can carry nested text blocks.
    /// Scans without parsing or copying string payloads so a user prompt or fork directive after a long
    /// `tool_result` is never missed, while a multi-megabyte tool-only line is still proven tool-only in O(1) memory.
    private struct ClaudeUserTextScanner {
        enum Verdict { case undecided, mayHaveText, toolOnly }
        private enum Key { case none, message, content, type, other }
        private enum ExpectedValue { case none, messageBrace, contentBracket, blockTypeQuote, blockTypeString }

        private(set) var verdict: Verdict = .undecided
        private var depth = 0
        private var messageDepth: Int?
        private var contentDepth: Int?
        private var blockTypeKnown: Bool?
        private var inString = false
        private var escaped = false
        private var capturingKey = false
        private var keyBytes: [UInt8] = []
        private var lastKey: Key = .none
        private var expectingValue: ExpectedValue = .none
        private var typeBytes: [UInt8] = []

        private static let messageName = Array("message".utf8)
        private static let contentName = Array("content".utf8)
        private static let typeName = Array("type".utf8)
        private static let textName = Array("text".utf8)
        private static let toolResultName = Array("tool_result".utf8)

        private mutating func decide(_ v: Verdict) -> Verdict {
            verdict = v
            return v
        }

        private func classifyKey() -> Key {
            if keyBytes == Self.messageName { return .message }
            if keyBytes == Self.contentName { return .content }
            if keyBytes == Self.typeName { return .type }
            return .other
        }

        @discardableResult
        mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>) -> Verdict {
            guard verdict == .undecided, let base = bytes.baseAddress else { return verdict }
            let n = bytes.count
            var i = 0
            while i < n {
                let byte = base[i]
                if inString {
                    if expectingValue == .blockTypeString {
                        if byte == UInt8(ascii: "\\") { return decide(.mayHaveText) }
                        if byte == UInt8(ascii: "\"") {
                            inString = false
                            expectingValue = .none
                            if typeBytes == Self.textName { return decide(.mayHaveText) }
                            guard typeBytes == Self.toolResultName else { return decide(.mayHaveText) }
                            blockTypeKnown = true
                        } else {
                            if typeBytes.count >= Self.toolResultName.count { return decide(.mayHaveText) }
                            typeBytes.append(byte)
                        }
                        i += 1
                        continue
                    }
                    if capturingKey {
                        if escaped {
                            escaped = false
                            capturingKey = false
                        } else if byte == UInt8(ascii: "\\") {
                            escaped = true
                            capturingKey = false
                        } else if byte == UInt8(ascii: "\"") {
                            inString = false
                            capturingKey = false
                            lastKey = classifyKey()
                        } else if keyBytes.count >= Self.messageName.count {
                            capturingKey = false
                        } else {
                            keyBytes.append(byte)
                        }
                        i += 1
                        continue
                    }
                    if escaped {
                        escaped = false
                        i += 1
                        continue
                    }
                    while i < n {
                        let b = base[i]
                        if b == UInt8(ascii: "\"") {
                            inString = false
                            lastKey = .other
                            i += 1
                            break
                        }
                        if b == UInt8(ascii: "\\") {
                            escaped = true
                            i += 1
                            break
                        }
                        i += 1
                    }
                    continue
                }

                if expectingValue != .none {
                    if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                        i += 1
                        continue
                    }
                    switch expectingValue {
                    case .messageBrace:
                        guard byte == UInt8(ascii: "{") else { return decide(.mayHaveText) }
                        expectingValue = .none
                        depth += 1
                        messageDepth = depth
                        lastKey = .none
                    case .contentBracket:
                        guard byte == UInt8(ascii: "[") else { return decide(.mayHaveText) }
                        expectingValue = .none
                        depth += 1
                        contentDepth = depth
                        lastKey = .none
                    case .blockTypeQuote:
                        guard byte == UInt8(ascii: "\"") else { return decide(.mayHaveText) }
                        expectingValue = .blockTypeString
                        inString = true
                        escaped = false
                        capturingKey = false
                        typeBytes.removeAll(keepingCapacity: true)
                    case .blockTypeString, .none:
                        break
                    }
                    i += 1
                    continue
                }

                switch byte {
                case UInt8(ascii: "\""):
                    if depth == contentDepth { return decide(.mayHaveText) } // an unfamiliar non-object content block
                    inString = true
                    escaped = false
                    lastKey = .none
                    if depth == 1 || depth == messageDepth || (contentDepth != nil && depth == contentDepth! + 1) {
                        capturingKey = true
                        keyBytes.removeAll(keepingCapacity: true)
                    } else {
                        capturingKey = false
                    }
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    lastKey = .none
                    if let contentDepth, depth == contentDepth + 1 {
                        guard byte == UInt8(ascii: "{") else { return decide(.mayHaveText) }
                        blockTypeKnown = false
                    }
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if let contentDepth, depth == contentDepth + 1 {
                        guard blockTypeKnown == true else { return decide(.mayHaveText) }
                        blockTypeKnown = nil
                    }
                    if depth == contentDepth {
                        contentDepth = nil
                        return decide(.toolOnly)
                    }
                    if depth == messageDepth { messageDepth = nil }
                    guard depth > 0 else { return decide(.mayHaveText) }
                    depth -= 1
                    lastKey = .none
                case UInt8(ascii: ":"):
                    let key = lastKey
                    lastKey = .none
                    guard key != .none else { return decide(.mayHaveText) }
                    if depth == 1, key == .message {
                        expectingValue = .messageBrace
                    } else if depth == messageDepth, key == .content {
                        expectingValue = .contentBracket
                    } else if let contentDepth, depth == contentDepth + 1, key == .type {
                        expectingValue = .blockTypeQuote
                    }
                case 0x20, 0x09, 0x0A, 0x0D:
                    break
                case UInt8(ascii: ","):
                    lastKey = .none
                default:
                    if depth == contentDepth { return decide(.mayHaveText) }
                    lastKey = .none
                }
                i += 1
            }
            return verdict
        }

        func mayHaveUserText() -> Bool { verdict != .toolOnly }
    }

    private static func isClaudeUserToolResultHead(_ line: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = line.baseAddress, line.count > 0 else { return false }
        let limit = min(line.count, 512)
        let toolUse: StaticString = "\"tool_use_id\""
        let userType: StaticString = "\"type\":\"user\""
        return memmem(base, limit, toolUse.utf8Start, toolUse.utf8CodeUnitCount) != nil
            && memmem(base, limit, userType.utf8Start, userType.utf8CodeUnitCount) != nil
    }

    /// Whether a Claude Code user record may contain speech beside a tool result.
    private static func claudeMayHaveUserText(_ line: UnsafeBufferPointer<UInt8>) -> Bool {
        var scanner = ClaudeUserTextScanner()
        scanner.feed(line)
        return scanner.mayHaveUserText()
    }

    /// What one line of a Claude Code transcript says.
    ///
    /// - `assistant`: its `text` blocks are the reply; `tool_use` blocks are tool calls. `thinking` blocks are
    ///   not searched — 4,719 of the 6,286 in this Mac's 40 newest transcripts are empty, signature only.
    /// - `user` with `tool_result` blocks: tool output.
    /// - `user` otherwise: a prompt, unless Claude Code wrote it itself. It marks those `isMeta` (skill bodies,
    ///   caveats), `isCompactSummary`, `promptSource: "system"` or an `origin.kind` other than `human`
    ///   (task notifications, auto-continuations); older builds mark none of the last two, so a leading
    ///   `<tag>…</tag>` block is dropped as well (`claudeUserWords`).
    /// - `attachment` of type `queued_command` in `prompt` mode: what was typed while a turn was running. The
    ///   2.1.287 binary shows exactly these as a user turn in its own transcript view
    ///   (`type==="queued_command"&&commandMode==="prompt"&&!isMeta&&…origin`); every other attachment is context
    ///   Claude Code injected and is not searched.
    static func claudeSegments(_ line: Data, includeTools: Bool) -> [Segment] {
        // Which kind of record this is shows in its first bytes: a user record's `type` precedes its `message`,
        // and an assistant record opens with the API's own `"type":"message"` object. Only a line that shows
        // neither there is searched to its end for the three markers.
        let head = line.prefix(512)
        let headIsUser = claudeUser.matches(head)
        if !headIsUser, !claudeMessage.matches(head), !claudeQueued.matches(head),
           !claudeUser.matches(line), !claudeAssistant.matches(line), !claudeQueued.matches(line) { return [] }
        // A tool result, which is two thirds of a transcript's bytes, is not opened unless it was asked for. The
        // key can only be structure: inside a string its quotes would be escaped. A text block beside it is a
        // prompt — a fork's directive — and is read for that.
        if !includeTools, headIsUser, JSONL.contains(line, claudeToolResult),
           !line.withUnsafeBytes({ claudeMayHaveUserText($0.bindMemory(to: UInt8.self)) }) { return [] }
        guard let record = claudeRecord(line) else { return [] }
        let at = record.string("timestamp")
        switch record.string("type") {
        case "assistant":
            guard let message = record.dict("message") else { return [] }
            if let text = message.string("content") { return [Segment(speaker: .agent, text: text, stamp: at)] }
            var out: [Segment] = []
            for block in (message["content"] as? [[String: Any]]) ?? [] {
                switch block.string("type") {
                case "text":
                    if let text = block.string("text"), !text.isEmpty { out.append(Segment(speaker: .agent, text: text, stamp: at)) }
                case "tool_use" where includeTools:
                    let text = leafText(block["input"])
                    if !text.isEmpty { out.append(Segment(speaker: .toolCall(block.string("name") ?? "tool"), text: text, stamp: at)) }
                default: break
                }
            }
            return out
        case "user":
            guard let message = record.dict("message") else { return [] }
            let injected = ClaudeTranscripts.isInjectedUserRecord(record)
            if let text = message.string("content") {
                guard !injected, let own = claudeUserWords(text).nonEmpty else { return [] }
                return [Segment(speaker: .you, text: own, stamp: at)]
            }
            var out: [Segment] = []
            for block in (message["content"] as? [[String: Any]]) ?? [] {
                switch block.string("type") {
                case "text" where !injected:
                    if let own = block.string("text").map(claudeUserWords)?.nonEmpty { out.append(Segment(speaker: .you, text: own, stamp: at)) }
                case "tool_result" where includeTools:
                    let raw = block.string("content")
                        ?? ((block["content"] as? [[String: Any]])?.compactMap { $0.string("text") }.joined(separator: "\n") ?? "")
                    // Claude Code appends its own notes to a tool's output — "This memory is 3 days old…", 142 times
                    // here — which are context it added, not what the tool returned.
                    let text = withoutTaggedBlocks(raw, named: "system-reminder")
                    if !text.isEmpty { out.append(Segment(speaker: .toolOutput(nil), text: text, stamp: at)) }
                default: break
                }
            }
            return out
        case "attachment":
            guard let attachment = record.dict("attachment"), attachment.string("type") == "queued_command",
                  attachment.string("commandMode") == "prompt", attachment.bool("isMeta") != true,
                  (attachment.dict("origin")?.string("kind")).map({ $0 == "human" }) ?? true else { return [] }
            let typed = attachment.string("prompt")
                ?? ((attachment["prompt"] as? [[String: Any]])?.compactMap { $0.string("text") }.joined(separator: "\n") ?? "")
            guard let own = claudeUserWords(typed).nonEmpty else { return [] }
            return [Segment(speaker: .you, text: own, stamp: attachment.string("timestamp") ?? at)]
        default:
            return []
        }
    }

    /// The fields `claudeSegments` reads, without parsing the copy of a tool result Claude Code writes beside it.
    ///
    /// A long line is long because of one tool result, and the line repeats it under a top-level
    /// `toolUseResult` — the whole file for a Read, the whole base64 for a screenshot (see `JSONL.rawValues`).
    /// Under a megabyte the line is simply parsed; over it, only `message` and the handful of flags are.
    private static func claudeRecord(_ line: Data) -> [String: Any]? {
        if line.count <= 1 << 20 { return JSONL.object(line) }
        var record: [String: Any] = [:]
        for key in ["type", "timestamp", "isMeta", "isCompactSummary", "promptSource", "origin", "message", "attachment"] {
            guard let raw = JSONL.rawValue(line, topLevelKey: key), !JSONC.nestsTooDeep(raw),
                  let value = try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed]) else { continue }
            record[key] = value
        }
        return record.isEmpty ? nil : record
    }

    /// `text` without any `<name>…</name>` block, wherever it sits; an unclosed tag is left as written.
    static func withoutTaggedBlocks(_ text: String, named name: String) -> String {
        let open = "<\(name)>", close = "</\(name)>"
        guard text.contains(open) else { return text }
        var out = "", rest = Substring(text)
        while let start = rest.range(of: open), let end = rest[start.upperBound...].range(of: close) {
            out += rest[..<start.lowerBound]
            rest = rest[end.upperBound...]
            // A block between two words leaves a break, not one word made of both: "foo" and "bar" either side of a
            // reminder are not "foobar", which no line on disk holds and no search could find.
            if let before = out.last, !before.isWhitespace, let after = rest.first, !after.isWhitespace { out += "\n" }
        }
        out += rest
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Blocks Claude Code wraps around something the person did type. Their text is kept; any other leading
    /// `<tag>…</tag>` block is the harness speaking — a task notification, a local command's output — and goes.
    private static let claudeTypedTags: Set<String> = ["command-name", "command-args", "pasted_content", "bash-input"]

    /// The person's own words in a `user` record's text.
    ///
    /// On this Mac's 120 newest transcripts a non-meta user string opens with `<task-notification>` 150 times,
    /// `<command-name>` 39, `<local-command-stdout>` 38 and `<pasted_content>` 11 — the last of those inside a
    /// record Claude Code itself marks `origin.kind: human, promptSource: typed`. So the rule is structural, as
    /// `CodexSessions.withoutInjectedBlocks` is: a leading block is consumed only once its closing tag is found
    /// (an unterminated `<` is the person's own text), and the few blocks that wrap typed text keep theirs.
    static func claudeUserWords(_ raw: String) -> String {
        var rest = Substring(raw).drop { $0.isWhitespace }
        var kept: [String] = []
        while rest.first == "<" {
            let name = rest.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            guard !name.isEmpty, let open = rest.firstIndex(of: ">"),
                  let close = rest.range(of: "</\(name)>"), open < close.lowerBound else { break }
            if claudeTypedTags.contains(String(name)) {
                let inner = rest[rest.index(after: open)..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { kept.append(inner) }
            }
            rest = rest[close.upperBound...].drop { $0.isWhitespace }
        }
        // Claude Code's own marker for an interrupted turn, written as a user record.
        if TurnEnding.claudeInterruption(text: String(rest), at: nil, line: 0) == nil {
            let tail = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { kept.append(tail) }
        }
        return kept.joined(separator: " ")
    }

    // MARK: Codex

    private static let codexItem = JSONStringTag(key: "type", values: ["response_item"])
    private static let codexEvent = JSONStringTag(key: "type", values: ["event_msg"])
    private static let codexSpeechItems = JSONStringTag(key: "type", values: ["message"])
    private static let codexSpeechEvents = JSONStringTag(key: "type", values: ["UserMessage", "AgentMessage", "user_message", "agent_message"])

    /// What one line of a Codex rollout says.
    ///
    /// Codex writes a turn twice. `response_item` records are the conversation as the model receives it:
    /// `message` with `input_text`/`output_text` parts, `function_call` and `custom_tool_call` with their
    /// `…_output`, and `agent_message` between agents. `event_msg` records are the same turn as the interface
    /// shows it: `item_completed` with a `UserMessage` or `AgentMessage` item on current builds, `user_message`
    /// and `agent_message` on older ones. Over 440 rollouts here every one of 4,408 reply texts in the first
    /// family has an identical twin in the second, so the families are tagged and `Collector` counts a twin once.
    ///
    /// Tool calls and output are taken from `response_item` only. The event family repeats each command's
    /// output up to three times in one record (`aggregated_output`, `stdout`, `formatted_output`) and never
    /// holds one the first family lacks.
    ///
    /// A `user` item is not always the person: `<environment_context>`, the `AGENTS.md` envelope and every
    /// other injected block arrive in that role (1,103 of 2,181 user parts here), so the leading blocks are
    /// taken off as the indexer takes them off a title. Whether what is left may be shown is the caller's
    /// decision — see `codexHasUserEvents`. `developer` and `system` messages are never searched. The person's
    /// turn as an event is unwrapped the same way (`codexUserWords`): the IDE extension and attachments put a
    /// manifest above it, and automations write theirs in a block.
    ///
    /// An `agent_message` item is not the agent replying. It is one thread writing to another — a task, a
    /// message, a final answer — in an envelope (`Message Type:`, `Task name:`, `Sender:`, `Payload:`) whose
    /// payload is mostly encrypted: 2,015 of 2,015 here. It is read behind the tool switch, as a sub-agent's
    /// answer is for Claude Code, without its envelope, and named by its sender.
    static func codexSegments(_ line: Data, includeTools: Bool) -> [Segment] {
        if codexItem.matches(line) {
            if !includeTools, !codexSpeechItems.matches(line) { return [] }
        } else if codexEvent.matches(line) {
            guard codexSpeechEvents.matches(line) else { return [] }
        } else {
            return []
        }
        guard let record = JSONL.object(line), let payload = record.dict("payload") else { return [] }
        let at = record.string("timestamp")
        func texts(_ content: Any?) -> [String] {
            if let s = content as? String { return s.isEmpty ? [] : [s] }
            return ((content as? [[String: Any]]) ?? []).compactMap { $0.string("text")?.nonEmpty }
        }
        switch (record.string("type"), payload.string("type")) {
        case ("response_item", "message"):
            switch payload.string("role") {
            case "assistant":
                return texts(payload["content"]).map { Segment(speaker: .agent, text: $0, stamp: at, family: .items) }
            case "user":
                return texts(payload["content"]).compactMap { part in
                    if let goal = CodexSessions.userGoal(part) {
                        return goal.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty.map {
                            Segment(speaker: .you, text: $0, stamp: at, family: .goal)
                        }
                    }
                    return codexUserWords(part).nonEmpty.map { Segment(speaker: .you, text: $0, stamp: at, family: .items) }
                }
            default:
                return []
            }
        case ("response_item", "agent_message") where includeTools:
            let sender = payload.string("author").map { "message from \($0)" } ?? "message between agents"
            return texts(payload["content"]).compactMap { part in
                codexMessagePayload(part).nonEmpty.map { Segment(speaker: .toolOutput(sender), text: $0, stamp: at, family: .items) }
            }
        case ("response_item", "function_call") where includeTools, ("response_item", "custom_tool_call") where includeTools:
            var name = payload.string("name") ?? "tool"
            if let namespace = payload.string("namespace"), namespace.hasPrefix("mcp__"), !name.hasPrefix("mcp__") { name = "\(namespace)__\(name)" }
            // `arguments` is JSON carried as a string; what was passed is its values, not its escaping.
            let carried = payload.string("arguments") ?? payload.string("input") ?? ""
            let text = nestedJSON(carried).map(leafText) ?? carried
            return text.isEmpty ? [] : [Segment(speaker: .toolCall(name), text: text, stamp: at, family: .items)]
        case ("response_item", "function_call_output") where includeTools, ("response_item", "custom_tool_call_output") where includeTools:
            var text = CodexSessions.outputText(payload["output"])
            // Older builds wrap the text once more: `{"output": "…", "metadata": {…}}` as a string.
            if let inner = (nestedJSON(text) as? [String: Any])?.string("output") { text = inner }
            return text.isEmpty ? [] : [Segment(speaker: .toolOutput(nil), text: text, stamp: at, family: .items)]
        case ("event_msg", "user_message"):
            return texts(payload["message"]).compactMap { codexUserWords($0).nonEmpty.map { Segment(speaker: .you, text: $0, stamp: at, family: .events) } }
        case ("event_msg", "agent_message"):
            return texts(payload["message"]).map { Segment(speaker: .agent, text: $0, stamp: at, family: .events) }
        case ("event_msg", "item_completed"):
            guard let item = payload.dict("item") else { return [] }
            switch item.string("type") {
            case "UserMessage":
                return texts(item["content"]).compactMap { codexUserWords($0).nonEmpty.map { Segment(speaker: .you, text: $0, stamp: at, family: .events) } }
            case "AgentMessage": return texts(item["content"]).map { Segment(speaker: .agent, text: $0, stamp: at, family: .events) }
            default: return []
            }
        default:
            return []
        }
    }

    /// Headings a Codex client writes above the person's request. What they open is context — the file in the
    /// editor, its open tabs and selection, the files attached — and the request follows the last "My request"
    /// heading under them: 421, 206 and 33 of 3,731 user turns here.
    static let codexManifests = ["# Context from my IDE setup:", "# Files mentioned by the user:", "# Files pasted by the user:"]

    /// The person's own words in a Codex user turn: under a client's manifest only what follows its request
    /// heading, and never a leading block an automation or a tool wrote (`<heartbeat>`, a question's answer as
    /// JSON). A manifest with no request heading holds nothing typed.
    /// One rule with the index's first prompt and title (`CodexSessions.request`), so what a search finds as the
    /// person's words and what the row calls their request cannot disagree.
    static func codexUserWords(_ text: String) -> String {
        CodexSessions.request(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What one thread wrote to another, without the envelope Codex puts around it.
    static func codexMessagePayload(_ text: String) -> String {
        guard text.hasPrefix("Message Type:") else { return text }
        guard let payload = text.range(of: "Payload:") else { return "" }
        return text[payload.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let codexUserEvents = JSONStringTag(key: "type", values: ["UserMessage", "user_message"])

    /// Whether a rollout records the person's turns as events.
    ///
    /// When it does, those events are what the person typed, and a `user` item that survives
    /// `withoutInjectedBlocks` is something else Codex put in that role — in 328 such rollouts here, 114 parts:
    /// image markers and plain-text context such as a compaction's hand-over. When it does not — 112 rollouts,
    /// the threads Codex spawned itself, whose task arrives as a `user` item and nothing else — the item is the
    /// only record of the prompt. The first user turn's event sits just after the first user item, so the head
    /// of the file answers it. The needles can only be structure: inside a string their quotes are escaped.
    static func codexHasUserEvents(_ head: Data) -> Bool { codexUserEvents.matches(head) }

    /// The same question asked of the file: its first `limit` bytes, read a quarter of a megabyte at a time and
    /// no further than the first event. Reading the whole head at once cost 8 MB per reader and, for a common
    /// word, 8 MB per rollout — more than the scan itself reads of a file whose speech is 2 % of it.
    static func codexHasUserEvents(at url: URL, limit: Int) -> Bool {
        guard let source = transcriptReader(url) else { return false }
        defer { source.close() }
        let chunk = 256 * 1024, overlap = 64      // the needles are 19 and 21 bytes; one may straddle two reads
        var buffer = [UInt8](repeating: 0, count: chunk + overlap)
        var held = 0, total = 0
        var quoted = false, escaped = false
        while total < limit {
            let count = min(chunk, limit - total)
            let n = buffer.withUnsafeMutableBytes { source.read($0.baseAddress! + held, count) }
            guard n > 0 else { break }
            total += n
            // Compact only JSON's structural whitespace, preserving quoted bytes and escape state between
            // reads. An arbitrary amount of colon spacing can then straddle a chunk without requiring an
            // arbitrarily large overlap or buffering the whole 8 MB probe.
            var filled = held
            for i in held..<(held + n) {
                let byte = buffer[i]
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 { quoted = false }
                } else if byte == 0x22 { quoted = true }
                else if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { continue }
                buffer[filled] = byte
                filled += 1
            }
            if buffer.withUnsafeBufferPointer({ codexUserEvents.firstMatch(in: UnsafeBufferPointer(rebasing: $0[0..<filled])) != nil }) { return true }
            held = min(overlap, filled)
            buffer.withUnsafeMutableBytes { _ = memmove($0.baseAddress!, $0.baseAddress! + (filled - held), held) }
        }
        return false
    }

    // MARK: Antigravity

    /// What one line of an Antigravity transcript says. A line is one step (`step_index`, `source`, `type`, `status`,
    /// `created_at`, then `content`, `thinking`, `tool_calls` as the step has them — all 3,467 lines here open that way):
    ///
    /// - `USER_INPUT` is the prompt. Its `content` is what was sent: the typed words inside `<USER_REQUEST>`, then blocks
    ///   Antigravity adds (`<ADDITIONAL_METADATA>` with the local time, `<USER_SETTINGS_CHANGE>`), which are not.
    /// - `PLANNER_RESPONSE` is the reply, its `content`; its `tool_calls` (`name`, `args`) are tool calls. `thinking` is
    ///   not searched.
    /// - Any other step the model's tools ran (`source` `MODEL`: `RUN_COMMAND`, `VIEW_FILE`, `GENERIC`, …) is that tool's
    ///   output, named by the step. `SYSTEM` steps — history summaries, checkpoints, errors, Antigravity's own messages —
    ///   are not anyone's words.
    static func antigravitySegments(_ line: Data, includeTools: Bool) -> [Segment] {
        guard let record = JSONL.object(line) else { return [] }
        return antigravitySegments(record, includeTools: includeTools)
    }

    static func antigravitySegments(_ record: [String: Any], includeTools: Bool) -> [Segment] {
        let at = record.string("created_at")
        switch record.string("type") {
        case "USER_INPUT":
            let text = AntigravityConversations.typedText(record.string("content") ?? "")
            return text.contains(where: { !$0.isWhitespace }) ? [Segment(speaker: .you, text: text, stamp: at)] : []
        case "PLANNER_RESPONSE":
            var out: [Segment] = []
            if let text = record.string("content"), text.contains(where: { !$0.isWhitespace }) { out.append(Segment(speaker: .agent, text: text, stamp: at)) }
            guard includeTools else { return out }
            for call in (record["tool_calls"] as? [[String: Any]]) ?? [] {
                let asked = leafText(call["args"])
                if !asked.isEmpty { out.append(Segment(speaker: .toolCall(call.string("name") ?? "tool"), text: asked, stamp: at)) }
            }
            return out
        case let type?:
            guard includeTools, record.string("source") == "MODEL", let text = record.string("content"), !text.isEmpty else { return [] }
            return [Segment(speaker: .toolOutput(type == "GENERIC" ? nil : type.lowercased()), text: text, stamp: at)]
        case nil:
            return []
        }
    }

    // MARK: Values

    /// The strings in a JSON value, one per line, in a stable order. A tool call is searched by what was passed
    /// to it, so a parameter's name is never a passage.
    static func leafText(_ value: Any?) -> String {
        var out: [String] = []
        func walk(_ value: Any?, depth: Int) {
            guard depth < 32 else { return }
            switch value {
            case let text as String: if !text.isEmpty { out.append(text) }
            case let list as [Any]: for element in list { walk(element, depth: depth + 1) }
            case let object as [String: Any]: for key in object.keys.sorted() { walk(object[key], depth: depth + 1) }
            default: break
            }
        }
        walk(value, depth: 0)
        return out.joined(separator: "\n")
    }

    private static func nestedJSON(_ text: String) -> Any? {
        guard let first = text.utf8.first(where: { $0 != 0x20 && $0 != 0x0A }), first == UInt8(ascii: "{") || first == UInt8(ascii: "[") else { return nil }
        let data = Data(text.utf8)
        // A string holding JSON nests independently of the line around it: held to the same depth.
        guard !JSONC.nestsTooDeep(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: Lines that cannot hold a passage

    /// Whether a line is worth testing against the pattern at all, read off its first bytes.
    ///
    /// Speech is a sliver of a transcript. Over 220 of this Mac's Codex rollouts (1.68 GB) the records a search
    /// of prompts and replies can use are 1.8 % of the bytes; tool output in its `response_item` form is 46 %,
    /// the event family's copies of the same output 37 %, encrypted reasoning 4 %. In Claude Code's transcripts
    /// tool results are 64 %. So the pattern is only run over lines that could yield a passage for this query.
    ///
    /// The test only ever *rules out* a line it recognises — a writer that puts a record's tag first, which
    /// both do (`"payload":{"type":"` within 128 bytes on all 156,506 tagged Codex lines sampled, the item's
    /// type within 256; `"tool_use_id"` within 64 bytes of `"type":"user"` on 18,170 of 18,596 Claude tool
    /// results). A line laid out any other way is tested, and `codexSegments`/`claudeSegments` decide.
    static func lineMayMatter(_ line: UnsafeBufferPointer<UInt8>, agent: AgentKind, includeTools: Bool) -> Bool {
        guard let base = line.baseAddress, line.count > 0 else { return false }
        func offset(of needle: StaticString, from: Int = 0, within limit: Int) -> Int? {
            let end = min(line.count, limit)
            guard from < end, let hit = memmem(base + from, end - from, needle.utf8Start, needle.utf8CodeUnitCount) else { return nil }
            return base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
        }
        /// The quoted name that starts at `start`.
        func name(at start: Int, is expected: StaticString) -> Bool {
            let length = expected.utf8CodeUnitCount
            return start + length < line.count && memcmp(base + start, expected.utf8Start, length) == 0
                && base[start + length] == UInt8(ascii: "\"")
        }
        switch agent {
        case .claude:
            if includeTools { return true }
            return !(offset(of: "\"tool_use_id\"", within: 512) != nil && offset(of: "\"type\":\"user\"", within: 512) != nil
                     && !claudeMayHaveUserText(line))
        case .codex:
            let payloadTag: StaticString = "\"payload\":{\"type\":\""
            guard let payload = offset(of: payloadTag, within: 400) else { return true }
            let kind = payload + payloadTag.utf8CodeUnitCount
            if offset(of: "\"type\":\"response_item\"", within: payload) != nil {
                if name(at: kind, is: "message") { return true }
                if name(at: kind, is: "agent_message") { return includeTools }
                if name(at: kind, is: "reasoning") { return false }
                if name(at: kind, is: "function_call") || name(at: kind, is: "function_call_output")
                    || name(at: kind, is: "custom_tool_call") || name(at: kind, is: "custom_tool_call_output") { return includeTools }
                return true
            }
            if offset(of: "\"type\":\"event_msg\"", within: payload) != nil {
                if name(at: kind, is: "user_message") || name(at: kind, is: "agent_message") { return true }
                guard name(at: kind, is: "item_completed") else { return false }
                let itemTag: StaticString = "\"item\":{\"type\":\""
                guard let item = offset(of: itemTag, from: kind, within: kind + 400) else { return true }
                let itemKind = item + itemTag.utf8CodeUnitCount
                return name(at: itemKind, is: "UserMessage") || name(at: itemKind, is: "AgentMessage")
            }
            return true
        case .antigravity:
            // The step's own tags, in the first bytes of every line Antigravity writes: a prompt or a reply is always
            // read, a tool's step only when tools were asked for, and Antigravity's own steps never.
            let typeTag: StaticString = "\"type\":\""
            guard let type = offset(of: typeTag, within: 200) else { return true }
            let kind = type + typeTag.utf8CodeUnitCount
            if name(at: kind, is: "USER_INPUT") || name(at: kind, is: "PLANNER_RESPONSE") { return true }
            guard includeTools else { return false }
            if offset(of: "\"source\":\"MODEL\"", within: type) != nil { return true }
            // An unfamiliar layout, including spaces around source's colon, has not established that this
            // is a system record. Let the decoded envelope decide rather than dropping a tool's output.
            return offset(of: "\"source\":\"SYSTEM\"", within: type) == nil
        default:
            return true
        }
    }
}

// MARK: - One session's result

extension TranscriptSearch {
    struct SessionResult: Sendable, Equatable {
        /// The first `Limits.passagesPerSession`, in the order they were said.
        var passages: [Passage] = []
        /// Every passage the transcript holds, kept or not.
        var total = 0
        var bytesRead: Int64 = 0
        /// Records longer than `Limits.maxLineBytes`, which were skipped.
        var oversizeRecords = 0
        /// Database message records that were missing, malformed or too large to read.
        var unavailableRecords = 0
        /// True once the overall cap took this session's passages back; `total` still stands.
        var passagesReleased = false
    }

    enum NotSearched: Sendable, Hashable {
        /// OpenCode and Copilot CLI keep sessions as rows of a database, not as a file.
        case database
        /// The index names a file that is no longer on disk.
        case missing
        case unreadable
        /// An Antigravity conversation with no plain-text transcript beside it: one from before Antigravity wrote them.
        case noTranscript
    }

    enum Outcome: Sendable, Equatable {
        case searched(SessionResult)
        case notSearched(NotSearched)
        /// The scan was stopped partway through this file. Never stored: a half-read file is not a result.
        case cancelled
    }

    /// Gathers one transcript's passages: confirms each segment and counts Codex's twins once.
    struct Collector {
        let query: Query
        let limits: Limits
        private(set) var kept: [Passage] = []
        private(set) var total = 0
        private var next = 0
        private var itemTwins: [Int: Int] = [:], eventTwins: [Int: Int] = [:]

        init(query: Query, limits: Limits = .standard) {
            self.query = query
            self.limits = limits
        }

        /// The passage `segment` holds, if it holds one. Tool records only count when they were asked for.
        func passage(in segment: Segment) -> Passage? {
            if segment.speaker.isTool, !query.includeTools { return nil }
            guard let found = TranscriptSearch.find(query, in: segment.text, limit: limits.occurrencesPerMessage) else { return nil }
            return Passage(id: 0, speaker: segment.speaker, at: nil,
                           snippet: TranscriptSearch.snippet(of: found.text, around: found.range), occurrences: found.count)
        }

        mutating func add(_ segments: [Segment]) {
            for segment in segments {
                guard let passage = passage(in: segment) else { continue }
                // Codex's two families: the n-th time a text is said in one is the same saying as the n-th time
                // in the other, whichever is written first.
                if !segment.speaker.isTool {
                    var hasher = Hasher()
                    hasher.combine(segment.speaker); hasher.combine(segment.text)
                    let key = hasher.finalize()
                    switch segment.family {
                    case .goal: break
                    case .items:
                        itemTwins[key, default: 0] += 1
                        if itemTwins[key, default: 0] <= eventTwins[key, default: 0] { continue }
                    case .events:
                        eventTwins[key, default: 0] += 1
                        if eventTwins[key, default: 0] <= itemTwins[key, default: 0] { continue }
                    }
                }
                append(passage, stamp: segment.stamp, at: segment.at)
            }
        }

        private mutating func append(_ passage: Passage, stamp: String?, at: Date? = nil) {
            total += 1
            guard kept.count < limits.passagesPerSession else { return }
            var passage = passage
            passage.at = at ?? ClaudeTranscripts.date(stamp)
            passage.id = next
            next += 1
            kept.append(passage)
        }

        func result(bytesRead: Int64, oversizeRecords: Int = 0) -> SessionResult {
            SessionResult(passages: kept, total: total, bytesRead: bytesRead, oversizeRecords: oversizeRecords)
        }
    }
}

// MARK: - Reading

extension TranscriptSearch {
    enum ReadEnd: Equatable {
        case complete(bytes: Int64, oversizeRecords: Int)
        case failed
        case cancelled
    }

    /// Streams a file through one buffer and hands over each line the pattern is found in.
    ///
    /// Memory is the buffer: one read plus the line in progress, never the file. A line past `maxLineBytes` is
    /// discarded as it arrives and counted; a line `mayMatter` rules out by its first bytes is discarded as it
    /// arrives and not counted, because nothing in it was wanted.
    ///
    /// `read(2)` rather than a mapping: a transcript is a file an agent is writing to, and a mapped file that
    /// is truncated or sits on a volume that goes away faults the process, where a read returns an error.
    ///
    /// `unmatched`, with `mayMatter`, is handed each line the pattern is not found in.
    ///
    /// `mayMatter` is asked about each line before the pattern is (see `lineMayMatter`). With none, the pattern
    /// runs over the whole block of lines at once and a line is only cut out around a hit — on a miss, which
    /// is nearly always, the block is dropped without a line ever being found in it.
    static func scanLines(_ handle: FileHandle, pattern: BytePattern, limits: Limits = .standard,
                          mayMatter: ((UnsafeBufferPointer<UInt8>) -> Bool)? = nil,
                          unmatched: ((Data) -> Void)? = nil,
                          isCancelled: () -> Bool, _ candidate: (Data) -> Void) -> ReadEnd {
        scanLines(reading: fileReader(handle), pattern: pattern, limits: limits, mayMatter: mayMatter, unmatched: unmatched,
                  isCancelled: isCancelled, candidate)
    }

    /// Where a scan's bytes come from, as `read(2)` delivers them: up to `count` bytes into the buffer, how many, 0 at the
    /// end and -1 on a failure. A file's own descriptor, or a Codex rollout's decoded content (`Zstd.Stream.read`).
    typealias ByteReader = (UnsafeMutableRawPointer, Int) -> Int

    static func fileReader(_ handle: FileHandle) -> ByteReader {
        let fd = handle.fileDescriptor
        return { buffer, count in
            while true {
                let n = read(fd, buffer, count)
                if n < 0, errno == EINTR { continue }
                return n
            }
        }
    }

    /// The bytes of the transcript at `url`, and how many of the file's own bytes have been read so far: its content
    /// read through a decoder when Codex compressed it, which yields about three bytes for every one it reads. Nil when
    /// the file cannot be opened.
    static func transcriptReader(_ url: URL) -> (read: ByteReader, fileBytes: () -> Int64, close: () -> Void)? {
        if Zstd.isCompressed(url) {
            guard let stream = Zstd.Stream(url: url) else { return nil }
            return ({ stream.read(into: $0, count: $1) }, { Int64(stream.consumed) }, {})
        }
        guard let handle = FS.openForReading(url) else { return nil }
        var total: Int64 = 0
        let read = fileReader(handle)
        return ({ buffer, count in
            let n = read(buffer, count)
            if n > 0 { total += Int64(n) }
            return n
        }, { total }, { try? handle.close() })
    }

    /// `scanLines` over any `ByteReader`. The bytes it reports are the ones `reading` handed it.
    static func scanLines(reading: ByteReader, pattern: BytePattern, limits: Limits = .standard,
                          mayMatter: ((UnsafeBufferPointer<UInt8>) -> Bool)? = nil,
                          claudeToolOnlySkip: Bool = false,
                          unmatched: ((Data) -> Void)? = nil,
                          isCancelled: () -> Bool, _ candidate: (Data) -> Void) -> ReadEnd {
        let chunk = max(1, limits.chunkBytes)
        var capacity = chunk * 2
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        var length = 0          // bytes held; the buffer starts at the start of a line unless `skipping`
        var skipping = false    // inside a line that is not being kept: discard up to its newline
        var total: Int64 = 0
        var oversize = 0
        var activeClaudeScanner: ClaudeUserTextScanner?
        var activeClaudeScanned = 0
        var claudeLineChecked = false
        var skippingClaudeScanner: ClaudeUserTextScanner?
        func resetLineScan() {
            activeClaudeScanner = nil
            activeClaudeScanned = 0
            claudeLineChecked = false
        }

        func candidates(upTo end: Int) -> Bool {
            let base = buffer.assumingMemoryBound(to: UInt8.self)
            var handled = 0
            func hand(_ lineStart: Int, _ lineEnd: Int) -> Bool {
                autoreleasepool {
                    candidate(Data(bytesNoCopy: buffer + lineStart, count: lineEnd - lineStart, deallocator: .none))
                }
                handled += 1
                // A common word makes every line a candidate; the stop must not wait for the block to end.
                return handled % 64 != 0 || !isCancelled()
            }
            func newline(after position: Int) -> Int {
                guard position < end, let found = memchr(base + position, 0x0A, end - position) else { return end }
                return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
            }
            // A newline can arrive in the same read that crosses the size limit. Check complete lines too,
            // including ones with no match; otherwise chunk placement decides whether the limit applies.
            // Keep the block-wide fast path when no complete line could exceed the limit.
            if mayMatter != nil || end > limits.maxLineBytes {
                var lineStart = 0
                while lineStart < end {
                    let lineEnd = newline(after: lineStart)
                    let line = UnsafeBufferPointer(start: UnsafePointer(base + lineStart), count: lineEnd - lineStart)
                    if lineEnd > lineStart, mayMatter?(line) ?? true {
                        if line.count > limits.maxLineBytes {
                            oversize += 1
                        } else if pattern.firstMatch(in: line) != nil {
                            if !hand(lineStart, lineEnd) { return false }
                        } else if let unmatched {
                            autoreleasepool { unmatched(Data(bytesNoCopy: buffer + lineStart, count: lineEnd - lineStart, deallocator: .none)) }
                        }
                    }
                    lineStart = lineEnd + 1
                }
                return true
            }
            let region = UnsafeBufferPointer(start: UnsafePointer(base), count: end)
            var position = 0
            while position < end, let hit = pattern.firstMatch(in: region, from: position) {
                var lineStart = hit.lowerBound
                while lineStart > 0, base[lineStart - 1] != 0x0A { lineStart -= 1 }
                let lineEnd = newline(after: hit.upperBound)
                if !hand(lineStart, lineEnd) { return false }
                position = lineEnd + 1
            }
            return true
        }

        while true {
            if isCancelled() { return .cancelled }
            if capacity - length < chunk {
                let wanted = max(capacity * 2, length + chunk)
                let grown = UnsafeMutableRawPointer.allocate(byteCount: wanted, alignment: 1)
                grown.copyMemory(from: buffer, byteCount: length)
                buffer.deallocate()
                buffer = grown
                capacity = wanted
            }
            let n = reading(buffer + length, chunk)
            if n < 0 { return .failed }
            if n == 0 { break }
            total += Int64(n)
            var fresh = length      // where the bytes without a known newline begin
            length += n
            if skipping {
                let base = buffer.assumingMemoryBound(to: UInt8.self)
                guard let newline = memchr(buffer, 0x0A, length) else {
                    if var scanner = skippingClaudeScanner {
                        scanner.feed(UnsafeBufferPointer(start: UnsafePointer(base), count: length))
                        skippingClaudeScanner = scanner
                    }
                    length = 0
                    continue
                }
                let nl = buffer.distance(to: UnsafeMutableRawPointer(newline))
                if var scanner = skippingClaudeScanner {
                    scanner.feed(UnsafeBufferPointer(start: UnsafePointer(base), count: nl))
                    if scanner.mayHaveUserText() { oversize += 1 }
                    skippingClaudeScanner = nil
                }
                let after = nl + 1
                memmove(buffer, buffer + after, length - after)
                length -= after
                skipping = false
                resetLineScan()
                fresh = 0
            }
            // The last newline among the new bytes: everything before it is whole lines.
            let base = buffer.assumingMemoryBound(to: UInt8.self)
            var lastNewline = length - 1
            while lastNewline >= fresh, base[lastNewline] != 0x0A { lastNewline -= 1 }
            guard lastNewline >= fresh else {
                // The buffer is one line that has not ended yet.
                if claudeToolOnlySkip {
                    if !claudeLineChecked, length >= 512 {
                        claudeLineChecked = true
                        let prefix = UnsafeBufferPointer(start: UnsafePointer(base), count: length)
                        if isClaudeUserToolResultHead(prefix) {
                            activeClaudeScanner = ClaudeUserTextScanner()
                            activeClaudeScanned = 0
                        }
                    }
                    if var scanner = activeClaudeScanner {
                        if activeClaudeScanned < length {
                            scanner.feed(UnsafeBufferPointer(start: UnsafePointer(base + activeClaudeScanned), count: length - activeClaudeScanned))
                            activeClaudeScanned = length
                        }
                        activeClaudeScanner = scanner
                        if scanner.verdict == .toolOnly {
                            skipping = true
                            skippingClaudeScanner = nil
                            resetLineScan()
                            length = 0
                            continue
                        }
                        if length > limits.maxLineBytes {
                            skipping = true
                            skippingClaudeScanner = scanner
                            resetLineScan()
                            length = 0
                            continue
                        }
                    } else if length > limits.maxLineBytes {
                        skipping = true
                        oversize += 1
                        resetLineScan()
                        length = 0
                    }
                } else if let mayMatter, length >= 2_048, !mayMatter(UnsafeBufferPointer(start: UnsafePointer(base), count: length)) {
                    // Its first bytes already rule it out — `lineMayMatter` reads at most 2,048 — so it
                    // is let go as it arrives instead of being held until it ends. These are the long lines: a
                    // 25 MB tool result buffered by each of eight readers is 200 MB held to be thrown away.
                    skipping = true
                    length = 0
                } else if length > limits.maxLineBytes {
                    skipping = true
                    oversize += 1
                    length = 0
                }
                continue
            }
            if !candidates(upTo: lastNewline) { return .cancelled }
            let carried = length - (lastNewline + 1)
            memmove(buffer, buffer + lastNewline + 1, carried)
            length = carried
            resetLineScan()
        }
        // A file that does not end in a newline: its last line is still a line.
        if skipping {
            if let scanner = skippingClaudeScanner, scanner.mayHaveUserText() { oversize += 1 }
        } else if length > 0, !candidates(upTo: length) {
            return .cancelled
        }
        return .complete(bytes: total, oversizeRecords: oversize)
    }

    /// Searches one session's transcript. Synchronous and off the main actor; `isCancelled` is asked between
    /// reads, so a stop takes effect within a megabyte.
    static func search(path: String, agent: AgentKind, query: Query, limits: Limits = .standard,
                       isCancelled: () -> Bool = { false }) -> Outcome {
        if agent == .cursor, CursorSessions.source(from: path) != nil {
            guard !isCancelled() else { return .cancelled }
            let reading = CursorSessions.messages(path: path, maxMessageBytes: min(limits.maxLineBytes, 8_000_000), isCancelled: isCancelled)
            guard !isCancelled() else { return .cancelled }
            switch reading {
            case .failure(let failure):
                return .notSearched(failure == .missing ? .missing : .unreadable)
            case .success(let transcript):
                var collector = Collector(query: query, limits: limits)
                for message in transcript.messages {
                    guard !isCancelled() else { return .cancelled }
                    collector.add([Segment(speaker: message.speaker, text: message.text, at: message.at)])
                }
                var result = collector.result(bytesRead: transcript.bytesRead)
                result.unavailableRecords = transcript.skipped
                return .searched(result)
            }
        }
        if path.hasPrefix("db:") { return .notSearched(.database) }
        guard path.hasPrefix("/") else { return .notSearched(.missing) }
        var url = URL(fileURLWithPath: path)
        if agent == .antigravity {
            // The index names the conversation's own file, which is SQLite or encrypted; what was said is in the
            // transcript Antigravity writes beside it, when it wrote one.
            guard FS.exists(url) else { return .notSearched(.missing) }
            guard let transcript = AntigravityConversations.transcript(forConversation: path) else { return .notSearched(.noTranscript) }
            url = transcript
        }
        guard let source = transcriptReader(url) else {
            return .notSearched(FS.exists(url) ? .unreadable : .missing)
        }
        defer { source.close() }
        var collector = Collector(query: query, limits: limits)
        /// Codex: decided the first time a `user` item matches, and not before. See `codexHasUserEvents`.
        var userTurnsAreEvents: Bool?
        // Antigravity appends a replay of earlier steps to some logs. Count each step's passages once, while
        // keeping identical words said on distinct steps (and every record whose step index is missing).
        var antigravitySteps = Set<Int>()

        let includeTools = query.includeTools
        let mayMatter: ((UnsafeBufferPointer<UInt8>) -> Bool)? = switch agent {
        case .claude, .codex, .antigravity: { lineMayMatter($0, agent: agent, includeTools: includeTools) }
        default: nil
        }
        let end = scanLines(reading: source.read, pattern: query.transcriptAnchor, limits: limits, mayMatter: mayMatter,
                            claudeToolOnlySkip: agent == .claude && !includeTools,
                            isCancelled: isCancelled) { line in
            switch agent {
            case .codex:
                var segments = codexSegments(line, includeTools: query.includeTools)
                if segments.contains(where: { $0.speaker == .you && $0.family == .items && collector.passage(in: $0) != nil }) {
                    if userTurnsAreEvents == nil {
                        userTurnsAreEvents = codexHasUserEvents(at: url, limit: limits.userEventProbeBytes)
                    }
                    if userTurnsAreEvents == true { segments.removeAll { $0.speaker == .you && $0.family == .items } }
                }
                collector.add(segments)
            case .antigravity:
                guard let record = JSONL.object(line) else { return }
                let step = record.int("step_index")
                if let step, antigravitySteps.contains(step) { return }
                let passagesBefore = collector.total
                collector.add(antigravitySegments(record, includeTools: query.includeTools))
                // A raw hit can be in thinking or injected metadata. It must not suppress a later real passage.
                if collector.total > passagesBefore, let step { antigravitySteps.insert(step) }
            default:
                collector.add(claudeSegments(line, includeTools: query.includeTools))
            }
        }
        switch end {
        case .cancelled: return .cancelled
        case .failed: return .notSearched(.unreadable)
        case .complete(_, let oversize):
            // The file's own bytes: what the index's size and the scan's "searched" total are both counted in.
            return .searched(collector.result(bytesRead: source.fileBytes(), oversizeRecords: oversize))
        }
    }
}

// MARK: - A scan

extension TranscriptSearch {
    /// One session to search, as the index describes it.
    struct Target: Sendable, Equatable {
        var id: String
        var agent: AgentKind
        var path: String
        /// The size the index recorded. A finding is the answer for the file at this size; see `pending`.
        var bytes: Int64
        var revision: String? = nil
    }

    struct Finding: Sendable, Equatable {
        var id: String
        var bytes: Int64
        var outcome: Outcome
        var revision: String? = nil
    }

    /// How many files are read at once. Reading is the processor's work here once the files are cached, so
    /// this scales with the cores — and leaves two for the window the results are drawn in.
    static var defaultWorkers: Int { max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)) }

    /// Searches `targets` in order, several at a time, and yields each finding as it is ready. Ending the
    /// stream's consumer — cancelling the task that iterates it — stops the readers at their next block.
    static func scan(_ targets: [Target], query: Query, limits: Limits = .standard,
                     workers: Int = defaultWorkers) -> AsyncStream<Finding> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let queue = WorkQueue(count: targets.count, passageBudget: limits.passagesOverall)
            let task = Task.detached(priority: .userInitiated) {
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<max(1, min(workers, targets.count)) {
                        group.addTask {
                            while !Task.isCancelled, let index = queue.take() {
                                let target = targets[index]
                                let outcome = search(path: target.path, agent: target.agent, query: query, limits: limits) { Task.isCancelled }
                                if outcome == .cancelled { return }
                                // The consumer runs on the main actor and can be busy laying out the table.
                                // Apply the cap before yielding: an unbounded stream otherwise queues every
                                // snippet, even though the controller discards most of them when it catches up.
                                continuation.yield(Finding(id: target.id, bytes: target.bytes,
                                                           outcome: queue.retainPassages(in: outcome), revision: target.revision))
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Hands out indices in order to whichever reader is free.
    private final class WorkQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0
        private let count: Int
        private var remainingPassages: Int
        init(count: Int, passageBudget: Int) {
            self.count = count
            remainingPassages = max(0, passageBudget)
        }
        func take() -> Int? {
            lock.lock(); defer { lock.unlock() }
            guard next < count else { return nil }
            next += 1
            return next - 1
        }

        func retainPassages(in outcome: Outcome) -> Outcome {
            guard case .searched(var result) = outcome, !result.passages.isEmpty else { return outcome }
            lock.lock(); defer { lock.unlock() }
            if result.passages.count <= remainingPassages {
                remainingPassages -= result.passages.count
            } else {
                result.passages = []
                result.passagesReleased = true
            }
            return .searched(result)
        }
    }

    /// The listed sessions that still need reading, newest first: those with no finding, and those whose
    /// transcript has grown since it was read, or whose last read failed. Restoring a file or granting read
    /// access need not change its size; a repeated search must retry those failures.
    static func pending(in scope: [SessionRecord], findings: [String: Finding]) -> [Target] {
        scope.filter { record in
                guard let finding = findings[record.id] else { return true }
                if finding.bytes != record.searchBytes { return true }
                if finding.revision != record.searchRevision { return true }
                switch finding.outcome {
                case .notSearched(.missing), .notSearched(.unreadable), .notSearched(.noTranscript), .cancelled:
                    return true
                case .searched, .notSearched(.database):
                    return false
                }
            }
            .sorted { a, b in
                let l = a.startedAt ?? a.endedAt ?? .distantPast, r = b.startedAt ?? b.endedAt ?? .distantPast
                return l != r ? l > r : a.id < b.id
            }
            .map { Target(id: $0.id, agent: $0.agent, path: $0.transcriptPath, bytes: $0.searchBytes, revision: $0.searchRevision) }
    }
}

// MARK: - What a search covered

extension TranscriptSearch {
    /// The numbers the strip states: what matched, what was read, and what was not — by reason, because "12
    /// not searched" with no reason is the claim Herdway does not make.
    struct Summary: Sendable, Equatable {
        /// Listed sessions that have a transcript file, read or not.
        var transcripts = 0
        var searched = 0
        var searchedBytes: Int64 = 0
        var sessionsMatched = 0
        var passages = 0
        /// Listed sessions kept in a database, by agent.
        var database: [AgentKind: Int] = [:]
        var missing = 0
        var unreadable = 0
        /// Antigravity conversations with no plain-text transcript to read.
        var noTranscript = 0
        /// Listed, with a file, and no finding yet: still to come while a scan runs, left unread once it stops.
        var pending = 0
        /// Transcripts that held a record too long to buffer; that record was skipped.
        var oversizeRecords = 0
        var unavailableRecords = 0
        /// Spawned runs the table hides (Hide spawned runs), which are therefore not listed and not read.
        var hiddenRuns = 0
        /// Sessions whose passages were given up to the overall cap.
        var released = 0

        /// Listed sessions a finished scan could not answer for.
        var notSearched: Int { database.values.reduce(0, +) + missing + unreadable + noTranscript }
        /// Transcripts answered for so far, readable or not: the numerator of the progress line.
        var answered: Int { transcripts - pending }
        /// Whether "nothing matched" may be said without a qualification.
        var coveredEverything: Bool { pending == 0 && notSearched == 0 && hiddenRuns == 0 && oversizeRecords == 0 && unavailableRecords == 0 }
    }

    static func summary(scope: [SessionRecord], findings: [String: Finding], hiddenRuns: Int = 0) -> Summary {
        var s = Summary()
        s.hiddenRuns = hiddenRuns
        for record in scope {
            let isDatabase = record.transcriptPath.hasPrefix("db:") && CursorSessions.source(from: record.transcriptPath) == nil
            if !isDatabase { s.transcripts += 1 }
            guard let finding = findings[record.id], finding.bytes == record.searchBytes, finding.revision == record.searchRevision else {
                // A database-backed session needs no read to be answered for.
                if isDatabase { s.database[record.agent, default: 0] += 1 } else { s.pending += 1 }
                continue
            }
            switch finding.outcome {
            case .searched(let result):
                s.searched += 1
                s.searchedBytes += result.bytesRead
                if result.total > 0 { s.sessionsMatched += 1; s.passages += result.total }
                if result.oversizeRecords > 0 { s.oversizeRecords += 1 }
                s.unavailableRecords += result.unavailableRecords
                if result.passagesReleased { s.released += 1 }
            case .notSearched(.database): s.database[record.agent, default: 0] += 1
            case .notSearched(.missing): s.missing += 1
            case .notSearched(.unreadable): s.unreadable += 1
            case .notSearched(.noTranscript): s.noTranscript += 1
            case .cancelled: s.pending += 1
            }
        }
        return s
    }
}
