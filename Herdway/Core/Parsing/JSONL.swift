import Foundation

/// Streaming newline-delimited JSON reader that never loads a whole transcript into memory.
enum JSONL {
    /// A selected-session read is finite even while an agent appends to its rollout. Unlike the ordinary
    /// background reader, it also has a hard ceiling on one record and observes cancellation between reads.
    struct ReadControl: Sendable {
        var length: UInt64
        var maxRecordBytes = 32 << 20
        var chunkSize = 1 << 20
        var isCancelled: @Sendable () -> Bool = { Task.isCancelled }
        var progress: @Sendable (UInt64) -> Void = { _ in }
    }

    enum ReadOutcome: Sendable, Equatable { case complete, cancelled, readFailed, oversizedRecord, stopped }

    /// A byte ceiling does not bound Foundation's JSON tree: millions of tiny array members can fit in
    /// one record. Count structure outside strings before allowing a selected record to allocate a tree.
    static func hasBoundedStructure(_ line: Data, limit: Int = 100_000) -> Bool {
        line.withUnsafeBytes { raw in
            var quoted = false, escaped = false, nodes = 0
            for b in raw.bindMemory(to: UInt8.self) {
                if quoted {
                    if escaped { escaped = false }
                    else if b == 0x5C { escaped = true }
                    else if b == 0x22 { quoted = false }
                } else if b == 0x22 { quoted = true }
                else if b == 0x7B || b == 0x5B || b == 0x2C || b == 0x3A {
                    nodes += 1
                    if nodes > limit { return false }
                }
            }
            return true
        }
    }

    /// One step of a read: the next bytes, the end, or a read that failed.
    enum Piece { case bytes(Data), end, failed }

    /// The bytes of a Codex rollout Codex has compressed, in pieces: what `forEachLine` and `boundedLines` read in
    /// place of the file's own bytes for a `.zst` (`Zstd`).
    private static func pieces(of stream: Zstd.Stream) -> () -> Piece {
        {
            do { return try stream.next().map(Piece.bytes) ?? .end } catch { return .failed }
        }
    }

    /// The record buffer never exceeds `maxRecordBytes`; exceeding it stops before decoding or allocating
    /// the rest of that record. A short read before the captured length is a failure, not EOF success.
    ///
    /// A compressed rollout is read to the end of its content: Codex compresses only a rollout it has finished
    /// writing, so there is no growth to bound. Its progress is counted in the file's own bytes, the size
    /// `control.length` was taken from.
    static func boundedLines(at url: URL, control: ReadControl, _ body: (Data) -> Bool) -> ReadOutcome {
        if Zstd.isCompressed(url) {
            guard let stream = Zstd.Stream(url: url) else { return .readFailed }
            return boundedLines(control: control, next: pieces(of: stream), read: { stream.consumed }, body)
        }
        guard let handle = FS.openForReading(url) else { return .readFailed }
        defer { try? handle.close() }
        var read: UInt64 = 0
        return boundedLines(control: control, next: {
            guard read < control.length else { return .end }
            let count = Int(min(UInt64(max(1, control.chunkSize)), control.length - read))
            do {
                guard let next = try autoreleasepool(invoking: { try handle.read(upToCount: count) }), !next.isEmpty else { return .failed }
                read += UInt64(next.count)
                return .bytes(next)
            } catch { return .failed }
        }, read: { read }, body)
    }

    /// `boundedLines` over pieces from `next`; `read` is how far into the source they have come, for progress.
    private static func boundedLines(control: ReadControl, next: () -> Piece, read: () -> UInt64, _ body: (Data) -> Bool) -> ReadOutcome {
        var remainder = Data()
        let ceiling = max(1, control.maxRecordBytes)
        control.progress(0)
        reading: while true {
            if control.isCancelled() { return .cancelled }
            let chunk: Data
            switch next() {
            case .bytes(let bytes): chunk = bytes
            case .end: break reading
            case .failed: return .readFailed
            }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                if control.isCancelled() { return .cancelled }
                let newline = chunk[start...].firstIndex(of: 0x0A)
                let end = newline ?? chunk.endIndex
                guard end - start <= ceiling - remainder.count else { return .oversizedRecord }
                if let newline {
                    let keepGoing: Bool
                    if remainder.isEmpty {
                        keepGoing = end == start || autoreleasepool { body(chunk[start..<end]) }
                    } else {
                        remainder.append(chunk[start..<end])
                        keepGoing = autoreleasepool { body(remainder) }
                        remainder = Data()
                    }
                    if !keepGoing { return .stopped }
                    start = newline + 1
                } else {
                    remainder.append(chunk[start..<end])
                    start = end
                }
            }
            control.progress(read())
        }
        if control.isCancelled() { return .cancelled }
        if !remainder.isEmpty, !autoreleasepool(invoking: { body(remainder) }) { return .stopped }
        return .complete
    }

    /// Calls `body` for every line. Returns true only after reaching the end of the file; an open/read failure
    /// or a caller-requested stop returns false. Indexers use this to avoid caching a partial read as a whole
    /// transcript under an unchanged size and modification time.
    @discardableResult
    static func forEachLine(at url: URL, chunkSize: Int = 4 << 20, maxLineBytes: Int = JSONL.maxLineBytes, _ body: (Data) throws -> Bool) rethrows -> Bool {
        if Zstd.isCompressed(url) {
            guard let stream = Zstd.Stream(url: url) else { return false }
            return try forEachLine(next: pieces(of: stream), maxLineBytes: maxLineBytes, body)
        }
        guard let handle = FS.openForReading(url) else { return false }
        return try forEachLine(handle: handle, chunkSize: chunkSize, maxLineBytes: maxLineBytes, body)
    }

    /// The streaming half, shared with a regression that closes the handle after the first line to reproduce
    /// a read failure after useful records have already been delivered.
    @discardableResult
    static func forEachLine(handle: FileHandle, chunkSize: Int = 4 << 20, maxLineBytes: Int = JSONL.maxLineBytes, _ body: (Data) throws -> Bool) rethrows -> Bool {
        defer { try? handle.close() }
        return try forEachLine(next: {
            do {
                guard let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: max(1, chunkSize)) }), !chunk.isEmpty else { return .end }
                return .bytes(chunk)
            } catch { return .failed }
        }, maxLineBytes: maxLineBytes, body)
    }

    /// `forEachLine` over pieces from `next`. A failed piece ends the read at once: the unfinished line before it is
    /// not a line, and is not handed over.
    private static func forEachLine(next: () -> Piece, maxLineBytes: Int = JSONL.maxLineBytes, _ body: (Data) throws -> Bool) rethrows -> Bool {
        var remainder = Data()
        // A line past the ceiling is dropped up to its newline and the read reported as not whole. Gathered without
        // one, a transcript whose tail a crash filled with zeros — or 46 KB of zstd that expands to 1.5 GB of them —
        // was held in memory entire, by each of the eight files an index pass reads at once.
        var skipping = false, oversized = false
        reading: while true {
            let chunk: Data
            switch next() {
            case .bytes(let bytes): chunk = bytes
            case .end: break reading
            case .failed: return false
            }
            var start = chunk.startIndex
            if skipping {
                guard let nl = chunk.firstIndex(of: 0x0A) else { continue }
                skipping = false
                start = nl + 1
            }
            // A line longer than a chunk is gathered in `remainder`, each chunk appended once and searched once.
            // Joining the whole unfinished line to every new chunk and searching it again from its start was
            // quadratic in the line: one 256 MB line took 18.6 s.
            else if !remainder.isEmpty {
                let nl = chunk.firstIndex(of: 0x0A)
                if remainder.count + ((nl ?? chunk.endIndex) - start) > maxLineBytes {
                    remainder = Data()
                    oversized = true
                    guard let nl else { skipping = true; continue }
                    start = nl + 1
                } else {
                    guard let nl else { remainder.append(chunk); continue }
                    remainder.append(chunk[start..<nl])
                    var keepGoing = true
                    try autoreleasepool { keepGoing = try body(remainder) }
                    if !keepGoing { return false }
                    remainder = Data()
                    start = nl + 1
                }
            }
            while let nl = chunk[start...].firstIndex(of: 0x0A) {
                let line = chunk[start..<nl]
                // The slice, not a copy of it. `Data(line)` allocated and copied every line of every
                // transcript — 25.0 MB of it for this Mac's largest — for consumers that all read the bytes
                // and none of which assume a zero-based index: `JSONL.contains` scans through
                // `withUnsafeBytes`, `rawValues` offsets every range by `data.startIndex`, and
                // `JSONSerialization` takes a slice directly.
                // Each line in its own pool. Almost every caller hands the line to `JSONSerialization`, which
                // returns an autoreleased `NSDictionary` tree, and a bare `Thread` or a long synchronous job
                // on a cooperative thread drains nothing until it finishes: the whole file's worth of trees
                // stood at once. See `Memory` for the measurement that found the same shape in `GuardedIO`.
                if line.count > maxLineBytes {
                    oversized = true
                } else if !line.isEmpty {
                    var keepGoing = true
                    try autoreleasepool { keepGoing = try body(line) }
                    if !keepGoing { return false }
                }
                start = nl + 1
            }
            if start < chunk.endIndex {
                if chunk.endIndex - start > maxLineBytes {
                    remainder = Data()
                    oversized = true
                    skipping = true
                } else {
                    remainder = Data(chunk[start...])
                }
            } else {
                remainder = Data()
            }
        }
        if !remainder.isEmpty {
            var keepGoing = true
            try autoreleasepool { keepGoing = try body(remainder) }
            if !keepGoing { return false }
        }
        return !oversized
    }

    /// The longest line `forEachLine` gathers. Sixteen times the largest record a bounded read accepts
    /// (`maxRecordBytes`), and far past any record an agent has written; what is longer is not a record.
    static let maxLineBytes = 512 << 20

    /// `forEachLine` over pieces already in memory, with a ceiling a test can reach.
    static func forEachLine(pieces: [Data], maxLineBytes: Int, _ body: (Data) -> Bool) -> Bool {
        var rest = pieces[...]
        return forEachLine(next: { rest.popFirst().map(Piece.bytes) ?? .end }, maxLineBytes: maxLineBytes, body)
    }

    /// Reads the first line of a file without loading the rest. Codex writes its `session_meta` record there,
    /// and it can be tens of kilobytes because it embeds the whole base instruction text.
    static func firstLine(of url: URL, maxBytes: Int = 512 * 1024) -> Data? {
        if Zstd.isCompressed(url) {
            // Decoded only as far as the first newline, or `maxBytes`.
            guard let stream = Zstd.Stream(url: url) else { return nil }
            var data = Data()
            while data.count < maxBytes, let piece = try? stream.next() {
                data.append(piece.prefix(maxBytes - data.count))
                if piece.contains(0x0A) { break }
            }
            guard !data.isEmpty else { return nil }
            if let nl = data.firstIndex(of: 0x0A) { return Data(data[data.startIndex..<nl]) }
            return data
        }
        guard let handle = FS.openForReading(url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }
        if let nl = data.firstIndex(of: 0x0A) { return Data(data[data.startIndex..<nl]) }
        return data
    }

    /// Reads the last `bytes` of a file (aligned to line boundaries where possible).
    ///
    /// The partial first line is dropped by moving the slice's start, not by copying what follows it. The
    /// quota reader asks this for 8 MB at a time, up to six times in the phase that runs first on every
    /// launch, and the copy doubled each of those while it was made.
    static func tail(of url: URL, bytes: Int) -> Data? {
        if Zstd.isCompressed(url) {
            // The same tail, of the content: all of it is decoded to get there (`Zstd.suffix`).
            guard bytes > 0 else { return FS.exists(url) ? Data() : nil }
            // Read one preceding byte when available so a complete record starting on a line boundary is kept.
            let wanted = bytes < Int.max ? bytes + 1 : bytes
            guard let (data, total) = try? Zstd.suffix(of: url, count: wanted) else { return nil }
            guard total > bytes else { return data }
            guard let nl = data.firstIndex(of: 0x0A) else { return Data() }
            return data[(nl + 1)...]
        }
        guard let handle = FS.openForReading(url) else { return nil }
        defer { try? handle.close() }
        guard bytes > 0 else { return Data() }
        do {
            let size = try handle.seekToEnd()
            let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
            // Read the preceding byte too: when it is a newline, the requested tail already starts at a
            // complete record. Unconditionally skipping to the next newline discarded that record.
            try handle.seek(toOffset: start > 0 ? start - 1 : 0)
            // Bound the read to the size observed above. `readToEnd` can keep following a growing rollout,
            // making an advertised 256 KB/8 MB tail arbitrarily large while an agent is writing to it.
            let length = Int(size - start) + (start > 0 ? 1 : 0)
            let data = try autoreleasepool { try handle.read(upToCount: length) } ?? Data()
            guard start > 0 else { return data }
            guard let nl = data.firstIndex(of: 0x0A) else { return Data() }
            return data[(nl + 1)...]
        } catch {
            return nil
        }
    }

    /// Splits data into non-empty lines.
    ///
    /// Slices, not copies — the same rule `forEachLine` follows and for the same reason. `Data(data[…])` per
    /// line allocated a second copy of every byte handed in: an 8 MB Codex tail became 8 MB of buffer plus
    /// 8 MB of line copies, and the quota phase does that up to six times. Every consumer reads the bytes and
    /// none of them assumes a zero-based index; see the note in `forEachLine`.
    static func lines(in data: Data) -> [Data] {
        var out: [Data] = []
        var start = data.startIndex
        while let nl = data[start...].firstIndex(of: 0x0A) {
            if nl > start { out.append(data[start..<nl]) }
            start = nl + 1
        }
        if start < data.endIndex { out.append(data[start...]) }
        return out
    }

    /// `lines(in:)` walked one at a time, each inside its own autorelease pool. Return `false` to stop early.
    ///
    /// The same rule as `forEachLine(at:)` and for the same reason: the callers parse the line, the parse
    /// returns autoreleased Foundation objects, and the loops run where nothing drains a pool. The quota
    /// phase reads up to six Codex tails of 8 MB each and parses every `rate_limits` line in them — measured
    /// with the app's own footprint stamps, that phase alone took the process from **107 MB to 205 MB** in a
    /// tenth of a second, and it is the first phase of every launch.
    static func forEachLine(in data: Data, reversed: Bool = false, _ body: (Data) throws -> Bool) rethrows {
        // Walk the buffer directly. A quota read usually stops at a recent matching record: materialising
        // every line (and a second array to reverse them) allocated thousands of Data slice headers first.
        if reversed {
            var end = data.endIndex
            while end > data.startIndex {
                let newline = data[data.startIndex..<end].lastIndex(of: 0x0A)
                let start = newline.map { $0 + 1 } ?? data.startIndex
                if start < end {
                    let keepGoing = try autoreleasepool { try body(data[start..<end]) }
                    if !keepGoing { return }
                }
                end = newline ?? data.startIndex
            }
        } else {
            var start = data.startIndex
            while start < data.endIndex {
                let newline = data[start...].firstIndex(of: 0x0A)
                let end = newline ?? data.endIndex
                if start < end {
                    let keepGoing = try autoreleasepool { try body(data[start..<end]) }
                    if !keepGoing { return }
                }
                start = newline.map { $0 + 1 } ?? data.endIndex
            }
        }
    }

    /// One line as an object. Held to `JSONC.maxDepth` as every JSON Herdway parses is: `JSONSerialization` recurses once
    /// per level, and a 2.9 KB transcript line nesting a tool call's arguments 467 objects deep overflowed the 512 KB
    /// stack an index pass or a search runs on. The deepest of the 2,043,326 transcript lines on this Mac (Claude Code,
    /// Codex, Antigravity, Copilot; 2026-10-05) nests 22.
    static func object(_ line: Data) -> [String: Any]? {
        guard !JSONC.nestsTooDeep(line) else { return nil }
        return (try? JSONSerialization.jsonObject(with: line, options: [])) as? [String: Any]
    }

    /// Cheap substring test on raw bytes before paying for JSON parsing.
    ///
    /// A plain byte scan, not `Data.range(of:)`. Every line of every transcript passes through three to six of
    /// these before anything decides whether to parse it, and Foundation's search bridges through `NSData` and
    /// allocates: on this Mac's largest transcript — 25.0 MB in 1,334 lines — the record walk that calls it
    /// cost **304 ms of the 337 ms** a session timeline took to build, against a 200 ms budget, while the same
    /// walk in Python with a full `json.loads` per line costs 70 ms. The scan below is the same test, over the
    /// same bytes, without the bridge.
    static func contains(_ line: Data, _ needle: String) -> Bool {
        contains(line, Array(needle.utf8))
    }

    static func contains(_ line: Data, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, line.count >= needle.count else { return false }
        return line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            let limit = line.count - needle.count
            let first = needle[0]
            var i = 0
            while i <= limit {
                // Skip to the next candidate first byte, then compare the rest. Transcript needles are short
                // and their first byte is usually a quote, so the inner loop almost never runs past one byte.
                while i <= limit, base[i] != first { i += 1 }
                if i > limit { return false }
                var j = 1
                while j < needle.count, base[i + j] == needle[j] { j += 1 }
                if j == needle.count { return true }
                i += 1
            }
            return false
        }
    }
}

// MARK: - Targeted value extraction
//
// Claude Code writes each tool result twice: once as the `tool_result` block the model actually received, and
// again under the line's top-level `toolUseResult` key, which for Read, Edit and Write repeats the whole file
// and for an image repeats the base64 — the duplicate is a median 38 % of a result line here and up to 97 %.
// Handing a 22 MB line to JSONSerialization to read a few kilobytes of content is what made attribution by
// raw line bytes look attractive in the first place. These scanners pull out one named value as raw bytes,
// string-aware, so only that value is parsed.
extension JSONL {
    /// Raw JSON values of `key`, in document order.
    ///
    /// The scan tracks strings and their escapes, so a key name that appears inside a text value — a transcript
    /// that happens to discuss `"dimensions":` for instance — is never mistaken for a real key.
    ///
    /// - Parameters:
    ///   - topLevelOnly: match only members of the outermost object, which is what `message` and
    ///     `toolUseResult` are; a nested object with the same key name is then skipped.
    ///   - limit: stop after this many matches.
    static func rawValues(_ data: Data, key: String, topLevelOnly: Bool = false, limit: Int = .max) -> [Data] {
        guard limit > 0, !key.isEmpty, !data.isEmpty else { return [] }
        let needle = Array(key.utf8)
        // Ranges first, bytes after: copying out of the buffer while it is borrowed is not allowed.
        let ranges: [Range<Int>] = data.withUnsafeBytes { raw -> [Range<Int>] in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let n = raw.count
            var out: [Range<Int>] = []
            var i = 0
            while i < n, base[i] != UInt8(ascii: "{") { i += 1 }   // enter the outermost object
            guard i < n else { return [] }
            i += 1
            var depth = 0                     // 0 == a member of the outermost object
            var inString = false, escaped = false
            var stringStart = 0
            var candidate: Range<Int>? = nil  // the string that just closed; a key if a colon follows

            while i < n {
                let b = base[i]
                if inString {
                    if escaped { escaped = false }
                    else if b == UInt8(ascii: "\\") { escaped = true }
                    else if b == UInt8(ascii: "\"") { inString = false; candidate = stringStart..<i }
                    i += 1
                    continue
                }
                switch b {
                case UInt8(ascii: "\""): inString = true; stringStart = i + 1; candidate = nil
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; candidate = nil
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { return out }   // left the outermost object
                    depth -= 1; candidate = nil
                case UInt8(ascii: ":"):
                    let k = candidate
                    candidate = nil
                    guard let k, !topLevelOnly || depth == 0, k.count == needle.count else { break }
                    var same = true
                    for (o, c) in needle.enumerated() where base[k.lowerBound + o] != c { same = false; break }
                    guard same else { break }
                    var v = i + 1
                    while v < n, base[v] == 0x20 || base[v] == 0x09 || base[v] == 0x0A || base[v] == 0x0D { v += 1 }
                    guard v < n, let r = Self.valueRange(base, n, from: v) else { break }
                    out.append(r)
                    if out.count >= limit { return out }
                    i = r.upperBound
                    continue
                default: break
                }
                i += 1
            }
            return out
        }
        // Slices, not copies: they share the line's storage, and JSONSerialization reads them directly.
        return ranges.map { data[(data.startIndex + $0.lowerBound)..<(data.startIndex + $0.upperBound)] }
    }

    /// The raw JSON value of a key of the outermost object, or nil.
    static func rawValue(_ data: Data, topLevelKey key: String) -> Data? {
        rawValues(data, key: key, topLevelOnly: true, limit: 1).first
    }

    /// A string member without decoding unrelated content, including large tool outputs. Requiring a
    /// JSON string before decoding also keeps a deeply nested non-string out of Foundation's parser.
    static func string(_ data: Data, topLevelKey key: String) -> String? {
        guard let raw = rawValue(data, topLevelKey: key), raw.first == UInt8(ascii: "\"") else { return nil }
        return (try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])) as? String
    }

    /// The raw JSON values of several keys of the outermost object, from one pass over it: the first value of each key
    /// that is there.
    ///
    /// An Edit's or a Write's `toolUseResult` holds the file itself — `originalFile`, and for a Write `content` as
    /// well — around the few short members that say what the edit did. Asking `rawValue` for each of those walks the
    /// object once per key; this walks it once, and stops when every key asked for has been found.
    static func topLevelValues(_ data: Data, keys: Set<String>) -> [String: Data] {
        guard !keys.isEmpty, !data.isEmpty else { return [:] }
        let needles = keys.map { (key: $0, bytes: Array($0.utf8)) }
        let found: [(String, Range<Int>)] = data.withUnsafeBytes { raw -> [(String, Range<Int>)] in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let n = raw.count
            var out: [(String, Range<Int>)] = []
            var i = 0
            while i < n, base[i] != UInt8(ascii: "{") { i += 1 }
            guard i < n else { return [] }
            i += 1
            var depth = 0
            var inString = false, escaped = false
            var stringStart = 0
            var candidate: Range<Int>? = nil
            while i < n {
                let b = base[i]
                if inString {
                    if escaped { escaped = false }
                    else if b == UInt8(ascii: "\\") { escaped = true }
                    else if b == UInt8(ascii: "\"") { inString = false; candidate = stringStart..<i }
                    i += 1
                    continue
                }
                switch b {
                case UInt8(ascii: "\""): inString = true; stringStart = i + 1; candidate = nil
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; candidate = nil
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { return out }
                    depth -= 1; candidate = nil
                case UInt8(ascii: ":"):
                    let k = candidate
                    candidate = nil
                    guard let k, depth == 0 else { break }
                    var v = i + 1
                    while v < n, base[v] == 0x20 || base[v] == 0x09 || base[v] == 0x0A || base[v] == 0x0D { v += 1 }
                    guard v < n, let r = Self.valueRange(base, n, from: v) else { break }
                    // Every member's value is skipped whole, wanted or not, so nothing inside one is read as a key.
                    if let match = needles.first(where: { needle in
                        needle.bytes.count == k.count && !out.contains { $0.0 == needle.key }
                            && needle.bytes.enumerated().allSatisfy { base[k.lowerBound + $0.offset] == $0.element }
                    }) {
                        out.append((match.key, r))
                        if out.count == needles.count { return out }
                    }
                    i = r.upperBound
                    continue
                default: break
                }
                i += 1
            }
            return out
        }
        var out: [String: Data] = [:]
        for (key, r) in found { out[key] = data[(data.startIndex + r.lowerBound)..<(data.startIndex + r.upperBound)] }
        return out
    }

    /// The bounds of the JSON value starting at `v`.
    private static func valueRange(_ base: UnsafePointer<UInt8>, _ n: Int, from v: Int) -> Range<Int>? {
        switch base[v] {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0, i = v, inString = false, escaped = false
            while i < n {
                let c = base[i]
                if inString {
                    if escaped { escaped = false }
                    else if c == UInt8(ascii: "\\") { escaped = true }
                    else if c == UInt8(ascii: "\"") { inString = false }
                } else if c == UInt8(ascii: "\"") { inString = true }
                else if c == UInt8(ascii: "{") || c == UInt8(ascii: "[") { depth += 1 }
                else if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") {
                    depth -= 1
                    if depth == 0 { return v..<(i + 1) }
                }
                i += 1
            }
            return nil
        case UInt8(ascii: "\""):
            var i = v + 1, escaped = false
            while i < n {
                let c = base[i]
                if escaped { escaped = false }
                else if c == UInt8(ascii: "\\") { escaped = true }
                else if c == UInt8(ascii: "\"") { return v..<(i + 1) }
                i += 1
            }
            return nil
        default:   // number, true, false, null
            var i = v
            while i < n, base[i] != UInt8(ascii: ","), base[i] != UInt8(ascii: "}"), base[i] != UInt8(ascii: "]") { i += 1 }
            // The last member of a pretty-printed object ends at a newline, not at the brace: `null\n` is `null`.
            while i > v, [0x20, 0x09, 0x0A, 0x0D].contains(base[i - 1]) { i -= 1 }
            return i > v ? v..<i : nil
        }
    }
}
