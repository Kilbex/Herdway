import Foundation
import CoreFoundation

/// JSON with comments and trailing commas (used by OpenCode `.jsonc`, Copilot `config.json`, Cursor files).
enum JSONC {
    static func strip(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        // Swift treats CRLF as one Character, so comparing it with "\n" never ends a line comment. And one element
        // per scalar, not per Character: a quote followed by a combining mark (`"\u{301}x"`) is one Character
        // that is not `"`, which flipped what counted as inside a string for the rest of the file.
        var chars = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").unicodeScalars.map(Character.init)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\" && i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1; continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                let start = i
                i += 2
                // Comments are whitespace: removing them must not turn `1/*...*/2` into `12`.
                out.append(" ")
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") {
                    if chars[i] == "\n" { out.append("\n") }
                    i += 1
                }
                // Keep an unclosed comment invalid, including one after an otherwise complete object.
                guard i + 1 < chars.count else { return out + String(chars[start...]) }
                i += 2; continue
            }
            out.append(c); i += 1
        }
        // remove trailing commas: `, }` / `, ]`
        chars = out.unicodeScalars.map(Character.init); out = ""; inString = false; i = 0
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\" && i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1; continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "," {
                var j = i + 1
                while j < chars.count, chars[j] == " " || chars[j] == "\n" || chars[j] == "\t" || chars[j] == "\r" { j += 1 }
                if j < chars.count, chars[j] == "}" || chars[j] == "]" { i += 1; continue }
            }
            out.append(c); i += 1
        }
        return out
    }

    /// Whether the text carries `//` or `/* */` comments outside strings. A rewrite through JSONSerialization
    /// would drop them silently, so an editor asks before it overwrites.
    static func hasComments(_ text: String) -> Bool {
        // By scalar, as `strip` reads it.
        let chars = text.unicodeScalars.map(Character.init)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                if c == "\\" { i += 2; continue }
                if c == "\"" { inString = false }
                i += 1; continue
            }
            if c == "\"" { inString = true; i += 1; continue }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" || chars[i + 1] == "*" { return true }
            i += 1
        }
        return false
    }

    /// Whether the text has a comma directly before a closing `}` or `]`, outside strings. Foundation's
    /// `JSONSerialization` accepts one without being asked to (checked on macOS 27), and `JSON.parse` — what
    /// Claude Code reads settings with — rejects the whole document, so this is the check a strict reader
    /// needs that Foundation cannot make. Scanned as UTF-8 so a CRLF is two bytes of whitespace, not one
    /// unrecognised `Character`.
    static func hasTrailingCommas(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var i = 0
        var inString = false
        while i < bytes.count {
            let b = bytes[i]
            if inString {
                if b == UInt8(ascii: "\\") { i += 2; continue }
                if b == UInt8(ascii: "\"") { inString = false }
                i += 1; continue
            }
            if b == UInt8(ascii: "\"") { inString = true }
            else if b == UInt8(ascii: ",") {
                var j = i + 1
                while j < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[j]) { j += 1 }
                if j < bytes.count, bytes[j] == UInt8(ascii: "}") || bytes[j] == UInt8(ascii: "]") { return true }
            }
            i += 1
        }
        return false
    }

    /// How deep objects and arrays may nest in a file Herdway parses. Nothing an agent reads nests past a dozen levels.
    ///
    /// `JSONSerialization` recurses once per level, and a scan runs on a thread with a 512 KB stack: a 2.8 KB
    /// `.mcp.json` of 470 nested objects — in a repository someone merely opened with an agent — overflowed it and
    /// ended the app on every scan that reached the file. TOML and YAML are bounded the same way (`TOMLParser.maxDepth`).
    static let maxDepth = 64

    /// Whether `data` opens more than `maxDepth` brackets inside one another, counted outside strings.
    /// This scans JSON, so JSONC callers must decide on the stripped bytes: a quote inside a comment can make
    /// the raw scan take containers for string content, or brackets inside a string for containers.
    static func nestsTooDeep(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            // No more opening brackets than the limit, wherever they are, cannot nest past it. This count vectorises
            // and the scan below does not: every transcript line is held to the limit (`JSONL.object`), and on this
            // Mac's largest transcript (79 MB) the count leaves 518 of 13,794 lines to scan, halving the cost.
            var opens = 0
            for b in raw { opens &+= (b == UInt8(ascii: "{") || b == UInt8(ascii: "[")) ? 1 : 0 }
            guard opens > maxDepth else { return false }
            var depth = 0
            var inString = false, escaped = false
            for b in raw {
                if inString {
                    if escaped { escaped = false } else if b == UInt8(ascii: "\\") { escaped = true } else if b == UInt8(ascii: "\"") { inString = false }
                    continue
                }
                switch b {
                case UInt8(ascii: "\""): inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                    if depth > maxDepth { return true }
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth = max(0, depth - 1)
                default: break
                }
            }
            return false
        }
    }

    /// The raw text is parsed as plain JSON only when its own scan clears it. A quote inside a comment can make that
    /// scan count brackets inside a string (`// 12" display` then `"<[>"`), so a raw scan that trips is not the
    /// answer: the stripped text, which is plain JSON, decides. Until the first comment the raw scan is exact, and
    /// `JSONSerialization` stops at that comment, so the raw attempt never nests deeper than the scan counted.
    static func parse(_ data: Data) -> Any? {
        parseWithSource(data)?.value
    }

    /// Preserve the exact JSON that parsed so a policy can check keys without stripping the document
    /// again. Large plain JSON (notably Claude's state file) never enters the comment parser.
    static func parseWithSource(_ data: Data) -> (value: Any, json: Data)? {
        if !nestsTooDeep(data), let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) { return (obj, data) }
        // The comment scans hold the text as an array of characters, sixteen bytes each, twice over: a 200 MB file
        // of zeros named `.mcp.json` in a project cost 14 s and 7 GB before it was called unreadable. A config a
        // person has commented is kilobytes; past `lenientLimit` only plain JSON is read.
        guard data.count <= lenientLimit else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let stripped = Data(strip(text).utf8)
        guard !nestsTooDeep(stripped),
              let obj = try? JSONSerialization.jsonObject(with: stripped, options: [.fragmentsAllowed]) else { return nil }
        return (obj, stripped)
    }

    /// The largest text read with comments and trailing commas allowed. The largest real config on this Mac that
    /// needs it is under 100 KB.
    static let lenientLimit = 4 << 20
    /// The largest file the `at:` readers open at all. `~/.claude.json`, the biggest file they are for, is a
    /// quarter of a megabyte here and tens of megabytes at its worst; a sparse multi-gigabyte file with a config's
    /// name is not a config, and reading it whole was never going to end.
    static let fileLimit: Int64 = 256 << 20

    static func object(at url: URL) -> [String: Any]? {
        guard FS.targetFileSize(url) <= fileLimit, let d = FS.readData(url) else { return nil }
        return parse(d) as? [String: Any]
    }

    // MARK: - Strict, for Claude Code's settings
    //
    // Claude Code 2.1.272 reads a settings file with `JSON.parse` after stripping a byte-order mark (`St` →
    // `JSON.parse(Wo(e))` in its bundle), and a file that does not parse contributes no settings at all. Read
    // leniently, a settings file with a comment or a trailing comma showed its permissions, hooks, overrides and
    // switches as in force — and no warning — while none of them were.

    /// Why Claude Code's strict parse rejects `data`, or nil when it accepts it. A blank file is accepted:
    /// Claude Code treats it as `{}`.
    static func strictError(_ data: Data) -> String? {
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        let text = String(decoding: body, as: UTF8.self)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        // Foundation accepts trailing commas even in its ordinary JSON parser. This byte scan must
        // apply at every size; the expensive comment stripping remains limited to small configs.
        if body.count > lenientLimit {
            if hasTrailingCommas(text) { return "it has a trailing comma" }
            if nestsTooDeep(Data(body)) { return "it nests more than \(maxDepth) levels deep" }
            if (try? JSONSerialization.jsonObject(with: Data(body), options: [.fragmentsAllowed])) != nil { return nil }
            return "it is not valid JSON"
        }
        if hasComments(text) { return "it contains comments" }
        if hasTrailingCommas(text) { return "it has a trailing comma" }
        if nestsTooDeep(Data(body)) { return "it nests more than \(maxDepth) levels deep" }
        do { _ = try JSONSerialization.jsonObject(with: Data(body), options: [.fragmentsAllowed]); return nil }
        catch { return (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription }
    }

    /// The object in a file Claude Code reads strictly; nil when it would reject the file, or the file is not an object.
    static func strictObject(at url: URL) -> [String: Any]? {
        guard FS.targetFileSize(url) <= fileLimit, let d = FS.readData(url), strictError(d) == nil else { return nil }
        let body = d.starts(with: [0xEF, 0xBB, 0xBF]) ? d.dropFirst(3) : d[...]
        if String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(body), options: [])) as? [String: Any]
    }

    /// The first key an object in `text` gives twice, as a path from the root (`permissions.allow`), or nil.
    /// Meant for text that parses; comments are not skipped. When `root` is supplied, unrelated
    /// duplicate keys are skipped so callers checking one setting can still detect a later duplicate.
    ///
    /// `JSON.parse` — how Claude Code, and every other agent written in JavaScript, reads its settings — keeps a
    /// repeated key's last value, and `JSONSerialization` keeps its first. Herdway showed the value the agent does
    /// not use; a splice changed the first copy, which the agent ignores; and a full render wrote the first value
    /// back as the only one, changing a setting the person had not touched.
    static func duplicateKey(in text: String, withinRoot root: String? = nil) -> String? {
        inspectKeys(in: Data(text.utf8), withinRoot: root).duplicate
    }

    /// Only keys need decoding. Walk UTF-8 in place, skipping even multi-megabyte string values without
    /// copying them. OpenCode also needs the order of its skill rules, which a dictionary cannot retain.
    static func inspectKeys(in data: Data, withinRoot root: String? = nil, orderedAt target: [String]? = nil)
        -> (duplicate: String?, ordered: [String]) {
        struct Frame { let isObject: Bool; let path: [String]; var keys: Set<String> = []; var expectingKey: Bool; var lastKey: String? }
        return data.withUnsafeBytes { bytes in
            var stack: [Frame] = []
            var ordered: [String] = []
            var i = 0
            while i < bytes.count {
                switch bytes[i] {
                case UInt8(ascii: "\""):
                    var j = i + 1
                    var escaped = false
                    while j < bytes.count, bytes[j] != UInt8(ascii: "\"") {
                        if bytes[j] == UInt8(ascii: "\\"), j + 1 < bytes.count { escaped = true; j += 1 }
                        j += 1
                    }
                    if stack.last?.expectingKey == true {
                        let key: String
                        if escaped, j < bytes.count,
                           let decoded = try? JSONSerialization.jsonObject(with: Data(bytes[i...j]), options: [.fragmentsAllowed]) as? String {
                            key = decoded
                        } else {
                            key = String(decoding: bytes[(i + 1)..<j], as: UTF8.self)
                        }
                        let index = stack.count - 1
                        let path = stack[index].path
                        if !stack[index].keys.insert(key).inserted, root == nil || (path.first ?? key) == root {
                            return ((path + [key]).joined(separator: "."), ordered)
                        }
                        if path == target { ordered.append(key) }
                        stack[index].expectingKey = false
                        stack[index].lastKey = key
                    }
                    i = j + 1
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    let isObject = bytes[i] == UInt8(ascii: "{")
                    var path = stack.last?.path ?? []
                    if let parent = stack.last?.lastKey { path.append(parent) }
                    stack.append(Frame(isObject: isObject, path: path, expectingKey: isObject))
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if !stack.isEmpty { stack.removeLast() }
                case UInt8(ascii: ","):
                    if stack.last?.isObject == true { stack[stack.count - 1].expectingKey = true }
                default:
                    break
                }
                i += 1
            }
            return (nil, ordered)
        }
    }

    /// Detailed parse error text for the Doctor, or nil when the file parses.
    static func validationError(at url: URL) -> String? {
        guard FS.targetFileSize(url) <= fileLimit else { return "it exceeds the \(fileLimit / (1 << 20)) MiB configuration read limit" }
        guard let d = FS.readData(url) else { return "unreadable" }
        if !nestsTooDeep(d), (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) != nil { return nil }
        // Use the same limits as `parse`: a rejected config must not be declared valid here, nor
        // allocate an unbounded scalar buffer just to explain a failed scan.
        guard d.count <= lenientLimit else { return "it is not readable as plain JSON; comment parsing is limited to \(lenientLimit / (1 << 20)) MiB" }
        let stripped = Data(strip(String(decoding: d, as: UTF8.self)).utf8)
        if nestsTooDeep(stripped) { return "nested more than \(maxDepth) levels deep" }
        do { _ = try JSONSerialization.jsonObject(with: stripped, options: [.fragmentsAllowed]); return nil }
        catch { return (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription }
    }
}

extension Dictionary where Key == String, Value == Any {
    func string(_ k: String) -> String? { self[k] as? String }
    /// Foundation bridges JSON `true` and `false` to `NSNumber` as well as `Bool`. A plain `as? Int` or
    /// `as? Double` turns them into 1 and 0; conversely `as? Bool` accepts JSON 1 and 0. Keep the JSON types
    /// distinct before using Swift's numeric casts.
    private func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }
    func bool(_ k: String) -> Bool? {
        guard let value = self[k], isBoolean(value) else { return nil }
        return value as? Bool
    }
    /// A fractional, oversized or non-finite JSON number is no integer; `Int(Double)` can trap on the last two.
    func int(_ k: String) -> Int? {
        guard let value = self[k], !isBoolean(value) else { return nil }
        if let n = value as? Int { return n }
        guard let n = value as? Double, n.isFinite, n.rounded(.towardZero) == n, abs(n) < 9e18 else { return nil }
        return Int(n)
    }
    func double(_ k: String) -> Double? {
        guard let value = self[k], !isBoolean(value) else { return nil }
        return (value as? Double) ?? (value as? Int).map(Double.init)
    }
    func dict(_ k: String) -> [String: Any]? { self[k] as? [String: Any] }
    func array(_ k: String) -> [Any]? { self[k] as? [Any] }
    func stringArray(_ k: String) -> [String]? { (self[k] as? [Any])?.compactMap { $0 as? String } }
}
