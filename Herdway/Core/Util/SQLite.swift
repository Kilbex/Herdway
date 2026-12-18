import Foundation
import Darwin
import SQLite3

/// Minimal read-only SQLite access (system libsqlite3). Opens databases in read-only mode so agent-owned
/// databases in WAL mode are never modified.
///
/// Q21, what an agent's database looks like to this library, measured on 2026-09-24 with the flags below against
/// stock SQLite writers (the copy Codex bundles through sqlx) and a copy of this Mac's `state_5.sqlite`:
///
/// - **A WAL file whose agent has let go of it** — no `-wal`, no `-shm` — is refused: `prepare` returns
///   SQLITE_CANTOPEN (14) in under 1 ms and creates nothing, and Apple's own `/usr/bin/sqlite3 -readonly` refuses
///   the same file with the same code. It is not rare. Stock SQLite deletes both sidecars when the last
///   connection closes, and Codex's pool (sqlx 0.9 defaults: `min_connections` 0, `idle_timeout` 10 min) closes
///   every connection after ten idle minutes, so Codex Desktop *running* leaves its thread index in this state
///   whenever it is idle. `ls` found it so at 00:09 on 09-19 and at 03:07:06 on 09-20 — 80 s after the scan whose
///   1,686 Codex records all carried the folder walk's signature. Read as immutable: all 2,525 threads.
/// - **A `-wal` beside it with no `-shm`** is read normally when the folder is writable (the library creates the
///   index) and refused with 14 when it is not. Immutable is then *wrong*: it ignores the WAL and answered 10 of
///   210 rows. So the file is copied and read where the index can be built — see `snapshot`.
/// - **Busy.** A WAL reader is never blocked by a writer, including one inside `BEGIN EXCLUSIVE`, an
///   uncommitted `ALTER TABLE` or a TRUNCATE checkpoint waiting on another reader. Only an exclusive *file*
///   lock blocks it: a writer in `locking_mode=EXCLUSIVE` (SQLITE_BUSY after 563 ms at the 500 ms timeout),
///   a rollback-journal writer committing (568 ms), and a WAL's last close, which checkpoints under one — 6 ms at
///   Codex's usual 4 MB of WAL, 77 ms at 64 MB, 222 ms at 256 MB. Codex uses neither of the first two.
/// - **Waits the busy timeout does not bound.** Another process holding the `-shm`'s dead-man-switch byte (it is
///   rebuilding the index) held a read inside SQLite's own retry loop for 10.2 s, which then failed with
///   SQLITE_PROTOCOL (15). Nothing here retries that: it has already cost more than every retry would.
enum SQLite {
    /// Why a read produced no rows, when the reason was not "there are none".
    ///
    /// This type exists because of one measured failure. `query` returned `[]` for a database that was
    /// missing, locked, busy, corrupt *or* merely quiet, and `CodexSessions.threads` read that emptiness as
    /// permission to fall back to walking `~/.codex/sessions` — a walk that recovers the rollout file and its
    /// timestamps and nothing else. On 2026-09-20 every one of the 1,686 Codex records in this Mac's cache
    /// carried that fallback's signature (no model, no CLI version, `source: "cli"`, and a project path on
    /// only the 132 recent enough for a full rollout parse), while Codex's own `state_5.sqlite` held a `cwd`
    /// for all 2,414 of its threads. Re-indexing the same machine from the same files moved Codex spend from
    /// $1,980 to $16,255 and project-attributed Codex tokens from 5.1 % to 100 %. Nothing on screen had said
    /// a word about it, because nothing in the code knew.
    ///
    /// So: a caller that will *change what it reports* on an empty result has to be able to ask why it was
    /// empty. `query` stays exactly as it was for the callers that only want rows.
    enum ReadFailure: Error, Equatable, Sendable {
        /// No file at that path. Not an error for an agent that has never run.
        case missing
        /// `sqlite3_open_v2` refused the file: permissions, a WAL sidecar it cannot use, not a database.
        case cannotOpen(code: Int32, message: String)
        /// The statement would not compile against this schema.
        case cannotPrepare(code: Int32, message: String)
        /// `sqlite3_step` stopped on an error rather than on the end of the result: `SQLITE_BUSY` after the
        /// busy timeout, `SQLITE_CORRUPT`, `SQLITE_IOERR`.
        case interrupted(code: Int32, message: String, rowsSoFar: Int)
        /// A bounded read found more rows than it can return. No partial rows are reported as complete.
        case rowLimitExceeded(limit: Int)
        /// The ordinary read failed as the first value says, and so did everything else that failure allows —
        /// asking again while the store was busy, or reading it another way — each named in `tried`. The first
        /// value is what T42 reports, unchanged: which call failed, with which code.
        indirect case exhausted(ReadFailure, tried: [String])

        /// The SQLite result code behind the failure, or 0 when there was no file to open. The extended code
        /// where the library gave one — SQLITE_BUSY_RECOVERY (261) is a different event from SQLITE_BUSY (5),
        /// and SQLITE_READONLY_CANTINIT (1288) from any other read-only refusal — so `code & 0xFF` is the
        /// primary code.
        var code: Int32 {
            switch self {
            case .missing: 0
            case .cannotOpen(let code, _), .cannotPrepare(let code, _), .interrupted(let code, _, _): code
            case .rowLimitExceeded: SQLITE_TOOBIG
            case .exhausted(let first, _): first.code
            }
        }

        /// One short clause, for a phase line, a coverage note or a diagnostic report. Never the path — the
        /// caller knows which store it asked about, and a path is the one thing in a report that can carry a
        /// client's name (round 8, T39).
        var clause: String {
            switch self {
            case .missing: "no database at that path"
            case .cannotOpen(let code, let message): "could not be opened (\(Self.named(code)): \(message))"
            case .cannotPrepare(let code, let message): "did not accept the query (\(Self.named(code)): \(message))"
            case .interrupted(let code, let message, let rows): "stopped after \(rows) row\(rows == 1 ? "" : "s") (\(Self.named(code)): \(message))"
            case .rowLimitExceeded(let limit): "exceeded the \(limit)-row read limit; the incomplete result was discarded"
            case .exhausted(let first, let tried): ([first.clause] + tried).joined(separator: "; ")
            }
        }

        /// "SQLite 14", or "SQLite 5, extended 261" when the extended code says more than the primary one.
        static func named(_ code: Int32) -> String {
            code & 0xFF == code ? "SQLite \(code)" : "SQLite \(code & 0xFF), extended \(code)"
        }

        /// Another connection holds a lock this read needs: worth asking again a moment later.
        var isBusy: Bool { [SQLITE_BUSY, SQLITE_LOCKED].contains(code & 0xFF) }

        /// The file was opened and the statement does not fit what is in it — "no such table", "no such column". That
        /// is the database's own answer, whichever way it was opened, and never a read that failed.
        var isSchemaAnswer: Bool {
            if case .cannotPrepare(let code, _) = self { return code & 0xFF == SQLITE_ERROR }
            return false
        }

        /// The file may be fine, but this connection could not use the write-ahead log's shared-memory index:
        /// the library would not create it (CANTOPEN), found it read-only and in need of rebuilding or locking
        /// (READONLY_RECOVERY, READONLY_CANTLOCK, READONLY_CANTINIT), or could not open, size, lock or map it
        /// (IOERR_SHM*). Each is answered by reading the file without that index. No other code is: a copy of
        /// a damaged or unreadable file is the same file, and READONLY_ROLLBACK — a hot rollback journal — says
        /// the main file holds pages of a transaction that never committed.
        var refusedWalIndex: Bool {
            switch code & 0xFF {
            case SQLITE_CANTOPEN: true
            case SQLITE_READONLY: [Self.readonlyRecovery, Self.readonlyCantlock, Self.readonlyCantinit].contains(code)
            case SQLITE_IOERR: [Self.ioerrShmOpen, Self.ioerrShmSize, Self.ioerrShmLock, Self.ioerrShmMap].contains(code)
            default: false
            }
        }
        // `primary | (n << 8)`: the Swift overlay does not import the extended-code macros.
        static let readonlyRecovery: Int32 = 8 | (1 << 8), readonlyCantlock: Int32 = 8 | (2 << 8), readonlyCantinit: Int32 = 8 | (5 << 8)
        static let ioerrShmOpen: Int32 = 10 | (18 << 8), ioerrShmSize: Int32 = 10 | (19 << 8)
        static let ioerrShmLock: Int32 = 10 | (20 << 8), ioerrShmMap: Int32 = 10 | (21 << 8)
    }

    /// How a read that answered got its answer.
    enum Route: Equatable, Sendable {
        /// The ordinary read-only open, on its first try.
        case direct
        /// The ordinary open again after a busy refusal, answering on attempt `attempts`.
        case retried(attempts: Int, first: ReadFailure)
        /// No write-ahead log beside the file held a frame, so the main file was the whole database and was read
        /// with `immutable=1`, which creates nothing and takes no lock.
        case immutable(after: ReadFailure?)
        /// A private copy of the file and its write-ahead log, read where SQLite may build the index it needs.
        case snapshot(after: ReadFailure)

        /// One sentence for the diagnostic report, or nil for `direct`.
        var note: String? {
            switch self {
            case .direct: nil
            case .retried(let n, let first): "answered on attempt \(n); the first attempt \(first.clause)"
            case .immutable(nil): "read as its main file alone: the checkpointed WAL database had no journal sidecars"
            case .immutable(let f?): "read as its main file alone: the ordinary read-only connection \(f.clause), and no write-ahead log beside it held a commit"
            case .snapshot(let f): "read from a private copy of it and its write-ahead log: the ordinary read-only connection \(f.clause)"
            }
        }
    }

    /// A read's rows or failure, and how it got there.
    struct Answer {
        var result: Result<[[String: Any]], ReadFailure>
        var route: Route = .direct
        /// Columns the caller asked for that the table does not have, read as NULL. See `answer(columns:…)`.
        var missingColumns: [String] = []

        /// What the diagnostic report says about this read, or nil when it went the ordinary way and found
        /// everything it asked for. An absent file is not news: most agents are not installed.
        var note: String? {
            var parts: [String] = []
            if case .failure(let f) = result, f != .missing { parts.append("not read: it \(f.clause)") }
            if case .success = result, let r = route.note { parts.append(r) }
            if !missingColumns.isEmpty {
                parts.append("no \(missingColumns.joined(separator: ", ")) column\(missingColumns.count == 1 ? "" : "s"), read as empty")
            }
            return parts.isEmpty ? nil : parts.joined(separator: "; ")
        }
    }

    /// How long a read waits on a busy database, and what it may try after.
    ///
    /// A read retries only on SQLITE_BUSY or SQLITE_LOCKED, and only while `budget` lasts: at the standard
    /// settings a lock that outlives every attempt costs 0.5 + 0.1 + 0.5 + 0.25 + 0.5 ≈ 1.9 s, against 0.5 s
    /// before, and a lock shorter than that is read rather than reported. A longer busy timeout alone is not
    /// the same thing: a lock released by its holder's last close takes the WAL with it, and a reader still
    /// waiting then meets the missing-sidecar refusal (measured: CANTOPEN after 883 ms of a 2,500 ms timeout),
    /// which only a fresh attempt routes to the fallback below.
    struct Patience: Sendable {
        /// SQLite's own busy handler, per attempt.
        var busyTimeoutMs: Int32 = 500
        /// The pauses between attempts after a busy refusal: one attempt more than there are pauses.
        var pauses: [TimeInterval] = [0.1, 0.25]
        /// No retry starts once this much time has passed since the first attempt began.
        var budget: TimeInterval = 2.0
        /// The most a snapshot may copy. On APFS the copy is a clone and costs nothing whatever the size; on a
        /// volume that cannot clone it is a real copy. `state_5.sqlite` is 15 MB here, OpenCode's 0.4 MB.
        var snapshotLimitBytes: Int64 = 1 << 30
        /// Test seams: called before each retry with the number of the attempt just refused, and after a
        /// snapshot's copy is taken and before it is checked.
        var beforeRetry: (@Sendable (Int) -> Void)?
        var afterSnapshotCopy: (@Sendable () -> Void)?

        static let standard = Patience()
        /// One attempt, as `query` always made: its callers' answer does not change with the reason.
        static let once = Patience(pauses: [])
    }

    /// The rows, or why there are none. `.success([])` means the database answered and had nothing to say.
    static func read(path: String, sql: String, binds: [String] = [], patience: Patience = .standard) -> Result<[[String: Any]], ReadFailure> {
        answer(path: path, sql: sql, binds: binds, patience: patience).result
    }

    /// Reduce each row while SQLite holds the read snapshot. A retry discards all rows from the failed attempt.
    static func projected(path: String, sql: String, patience: Patience, project: @escaping ([String: Any]) -> [String: Any]) -> Result<[[String: Any]], ReadFailure> {
        let a = answer(path: path, patience: patience) { db in rows(db, sql, [], project: project) }
        journal.record(a, for: path)
        return a.result
    }

    /// `read`, with the route it took.
    static func answer(path: String, sql: String, binds: [String] = [], patience: Patience = .standard) -> Answer {
        let a = answer(path: path, patience: patience) { db in rows(db, sql, binds) }
        journal.record(a, for: path)
        return a
    }

    /// `SELECT` over whichever of `wanted` the table has, a missing one read as NULL and named in the answer, and
    /// a missing `required` one — a column without which a row is no use — a failure that names it.
    ///
    /// An agent's schema grows with its versions — Codex added `thread_source`, `preview` and `name` to
    /// `threads` in three separate migrations — and a statement naming a column the file does not have is
    /// refused outright. Against an older Codex that sent the indexer to its fallback walk of `sessions/`:
    /// threads without titles, folders or models, sub-agents counted as sessions of their own, and archived
    /// threads gone. The column list is read on the same connection and inside the same read transaction as
    /// the rows, so they come from one snapshot. The earlier `selectList` asked on a connection of its own:
    /// a migration dropping a column between the two opens failed the read, and a busy refusal of the column
    /// query sent the full list to a schema that might not have it.
    static func answer(columns wanted: [String], required: [String] = [], from table: String, path: String,
                       tail: String = "", binds: [String] = [], patience: Patience = .standard) -> Answer {
        answer(columns: wanted, required: required, from: table, path: path, tail: { _ in tail }, binds: binds, patience: patience)
    }

    /// `answer(columns:…)`, building `tail` once the table's present columns are known so a `WHERE` clause never
    /// names an optional column an older schema lacks.
    static func answer(columns wanted: [String], required: [String] = [], from table: String, path: String,
                       tail: (Set<String>) -> String, binds: [String] = [], patience: Patience = .standard) -> Answer {
        var missing: [String] = []
        var a = answer(path: path, patience: patience) { db in
            let listed: [[String: Any]]
            switch rows(db, "SELECT name FROM pragma_table_info(?)", [table]) {
            case .success(let r): listed = r
            case .failure(let f): return .failure(f)
            }
            let present = Set(listed.compactMap { $0["name"] as? String })
            guard !present.isEmpty else { return .failure(.cannotPrepare(code: SQLITE_ERROR, message: "no such table: \(table)")) }
            if let absent = required.first(where: { !present.contains($0) }) {
                return .failure(.cannotPrepare(code: SQLITE_ERROR, message: "no such column: \(table).\(absent)"))
            }
            missing = wanted.filter { !present.contains($0) }
            let list = wanted.map { present.contains($0) ? $0 : "NULL AS \($0)" }.joined(separator: ", ")
            let clause = tail(present)
            return rows(db, "SELECT \(list) FROM \(table)" + (clause.isEmpty ? "" : " " + clause), binds)
        }
        if case .success = a.result { a.missingColumns = missing }
        journal.record(a, for: path)
        return a
    }

    /// `path` as an SQLite URI that opens it immutable. Every byte outside the unreserved set is percent-encoded,
    /// so a `?`, `#` or `%` in a folder name stays part of the path.
    static func immutableURI(_ path: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/-._~")
        return "file:" + (path.addingPercentEncoding(withAllowedCharacters: unreserved) ?? path) + "?immutable=1"
    }

    private static let readOnly = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX

    /// SQLite resolves symlinks via `realpath()` before placing `-wal`, `-shm`, and `-journal` beside
    /// the canonical file. Sidecar checks and clones must inspect the same canonical target.
    private static func canonicalPath(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// A checkpointed WAL store can be read directly. Other stores use the lock-aware connection
    /// and its bounded retries and copy fallback.
    private static func answer(path: String, patience: Patience, body: (OpaquePointer) -> Result<[[String: Any]], ReadFailure>) -> Answer {
        guard FileManager.default.fileExists(atPath: path) else { return Answer(result: .failure(.missing)) }
        let path = canonicalPath(path)
        if let answer = checkpointedAnswer(path, body: body) { return answer }
        let started = Date()
        var attempt = 1
        var first: ReadFailure?
        var result = session(path, flags: readOnly, busyMs: patience.busyTimeoutMs, body: body)
        while case .failure(let f) = result, f.isBusy, attempt <= patience.pauses.count {
            let pause = patience.pauses[attempt - 1]
            guard Date().timeIntervalSince(started) + pause < patience.budget else { break }
            if first == nil { first = f }
            patience.beforeRetry?(attempt)
            Thread.sleep(forTimeInterval: pause)
            attempt += 1
            result = session(path, flags: readOnly, busyMs: patience.busyTimeoutMs, body: body)
        }
        let refused: ReadFailure
        switch result {
        case .success(let r): return Answer(result: .success(r), route: first.map { .retried(attempts: attempt, first: $0) } ?? .direct)
        case .failure(let f): refused = f
        }
        if refused.isBusy {
            guard attempt > 1 else { return Answer(result: .failure(refused)) }
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            return Answer(result: .failure(.exhausted(refused, tried: ["refused the same way on each of \(attempt) attempts over \(seconds) s"])))
        }
        // A rollback journal with anything in it means the main file may hold pages of a transaction that has not
        // committed (or never will): neither way of reading the file without SQLite's locks can be trusted then.
        guard refused.refusedWalIndex, (Stamp(path + "-journal")?.size ?? 0) == 0 else { return Answer(result: .failure(refused)) }

        // With no frame in a write-ahead log every committed row is in the main file, and reading it immutable
        // creates nothing and takes no lock. Immutable is a promise that the file will not change, so it is
        // checked rather than trusted: a writer that arrives mid-read appends to a WAL of its own (that answer
        // is merely a moment old), and only a checkpoint rewrites the main file — then the answer is dropped and
        // the ordinary open, which the writer's own sidecars now let through, is asked once more.
        if !walHoldsFrames(path) {
            let before = Stamp(path)
            switch session(immutableURI(path), flags: readOnly | SQLITE_OPEN_URI, busyMs: patience.busyTimeoutMs, body: body) {
            case .success(let r) where Stamp(path) == before:
                return Answer(result: .success(r), route: .immutable(after: refused))
            case .success:
                if case .success(let r) = session(path, flags: readOnly, busyMs: patience.busyTimeoutMs, body: body) {
                    return Answer(result: .success(r), route: .retried(attempts: attempt + 1, first: refused))
                }
                return Answer(result: .failure(.exhausted(refused, tried: ["the file changed while it was read as its main file alone"])))
            // Read as its main file alone, the database answered: a table or column it does not have is that answer, as
            // from the ordinary open. Wrapped as a read that failed, it hid the schema from the callers that tell an older
            // store from an unreadable one — Antigravity leaves no sidecars beside a conversation it has closed, and every
            // older one read as "could not be read".
            case .failure(let f) where f.isSchemaAnswer && Stamp(path) == before:
                return Answer(result: .failure(f), route: .immutable(after: refused))
            case .failure(let f):
                return Answer(result: .failure(.exhausted(refused, tried: ["read as its main file alone, it \(f.clause)"])))
            }
        }
        switch snapshot(path, patience: patience, body: body) {
        case .success(let r): return Answer(result: .success(r), route: .snapshot(after: refused))
        case .failure(let notTaken):
            if let answer = notTaken.answer { return Answer(result: .failure(answer), route: .snapshot(after: refused)) }
            return Answer(result: .failure(.exhausted(refused, tried: [notTaken.why])))
        }
    }

    /// Apple's read-only connection reports CANTOPEN for every query on a checkpointed WAL store
    /// whose writer removed its sidecars. Read that state directly, then check it still held.
    private static func checkpointedAnswer(_ path: String, body: (OpaquePointer) -> Result<[[String: Any]], ReadFailure>) -> Answer? {
        func sidecarsAbsent() -> Bool {
            var info = stat()
            return ["-wal", "-shm", "-journal"].allSatisfy { lstat(path + $0, &info) == -1 && errno == ENOENT }
        }
        guard sidecarsAbsent(), let before = Stamp(path), before.size >= 100 else { return nil }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(immutableURI(path), &handle, readOnly | SQLITE_OPEN_URI, nil) == SQLITE_OK, let handle else { return nil }

        // Use SQLite's own file handle. Closing an independently opened descriptor for this inode
        // can release POSIX locks belonging to another SQLite connection in this process.
        var file: UnsafeMutablePointer<sqlite3_file>?
        var versions: UInt16 = 0
        guard sqlite3_file_control(handle, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
              let file, let read = file.pointee.pMethods?.pointee.xRead,
              read(file, &versions, 2, 18) == SQLITE_OK, versions == 0x0202 else { return nil }
        let result = body(handle)
        guard sidecarsAbsent(), Stamp(path) == before else { return nil }
        if case .failure(let failure) = result, !failure.isSchemaAnswer { return nil }
        return Answer(result: result, route: .immutable(after: nil))
    }

    /// Why a private copy gave no rows, and — when the copy was read and the statement did not fit its schema — that
    /// answer, which is the database's own (see `ReadFailure.isSchemaAnswer`).
    private struct NotRead: Error { var why: String; var answer: ReadFailure? = nil }

    /// The rows of a private copy of `path` and its write-ahead log, for a WAL that holds commits the main file
    /// lacks and an index this process may not build beside it.
    ///
    /// Reached only once the ordinary open has been refused its index, and every writer keeps one open, so no
    /// writer is expected — but one could arrive mid-copy, and a copy of a live WAL database can be torn. Two
    /// guards: each file is cloned whole (a clone is the file at one instant, and costs nothing on APFS), the
    /// log first; and both are compared, by inode, size and modification time, before and after — a checkpoint
    /// rewrites the main file and a commit grows the log, so either shows. The `-shm` is never copied: a fresh
    /// index is rebuilt from the log itself, where a copied one could describe frames the copy does not have.
    private static func snapshot(_ path: String, patience: Patience, body: (OpaquePointer) -> Result<[[String: Any]], ReadFailure>) -> Result<[[String: Any]], NotRead> {
        let wal = path + "-wal"
        let before = (Stamp(path), Stamp(wal))
        let bytes = (before.0?.size ?? 0) + (before.1?.size ?? 0)
        guard bytes <= patience.snapshotLimitBytes else {
            return .failure(NotRead(why: "a private copy was not taken: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) is over its \(ByteCountFormatter.string(fromByteCount: patience.snapshotLimitBytes, countStyle: .file)) limit"))
        }
        let dir = FileManager.default.temporaryDirectory.appending(path: "Herdway-SQLite-\(UUID().uuidString)", directoryHint: .isDirectory)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return .failure(NotRead(why: "a private copy was not taken: its folder could not be made")) }
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appending(path: "copy.sqlite").path
        let clone = copyfile_flags_t(COPYFILE_CLONE)
        if before.1 != nil, copyfile(wal, copy + "-wal", nil, clone) != 0 {
            return .failure(NotRead(why: "a private copy was not taken: its write-ahead log could not be copied (\(String(cString: strerror(errno))))"))
        }
        guard copyfile(path, copy, nil, clone) == 0 else {
            return .failure(NotRead(why: "a private copy was not taken: the file could not be copied (\(String(cString: strerror(errno))))"))
        }
        patience.afterSnapshotCopy?()
        guard Stamp(path) == before.0, Stamp(wal) == before.1 else {
            return .failure(NotRead(why: "the file changed while a private copy was being taken"))
        }
        switch session(copy, flags: readOnly, busyMs: patience.busyTimeoutMs, body: body) {
        case .success(let r): return .success(r)
        case .failure(let f): return .failure(NotRead(why: "a private copy of it and its write-ahead log \(f.clause)", answer: f.isSchemaAnswer ? f : nil))
        }
    }

    /// Whether a write-ahead log beside `path` holds a frame. Its 32-byte header carries no row, and a log
    /// truncated by a checkpoint — `PRAGMA wal_checkpoint(TRUNCATE)`, or a reader that created one — is 0 bytes.
    static func walHoldsFrames(_ path: String) -> Bool { (Stamp(canonicalPath(path) + "-wal")?.size ?? 0) > 32 }

    /// A file's identity and last change, to notice a write between two moments.
    private struct Stamp: Equatable {
        var inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int
        init?(_ path: String) {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            inode = st.st_ino; size = st.st_size
            seconds = st.st_mtimespec.tv_sec; nanoseconds = st.st_mtimespec.tv_nsec
        }
    }

    /// One connection and one read transaction around everything `body` asks, so a column list and the rows it
    /// shaped come from one snapshot of the file.
    private static func session(_ target: String, flags: Int32, busyMs: Int32, body: (OpaquePointer) -> Result<[[String: Any]], ReadFailure>) -> Result<[[String: Any]], ReadFailure> {
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(target, &db, flags, nil)
        guard opened == SQLITE_OK, let db else {
            // SQLite allocates the handle even when the open fails; it still has to be closed, and it is the
            // only thing that can say why.
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            let code = db.map { sqlite3_extended_errcode($0) } ?? opened
            if let db { sqlite3_close(db) }
            return .failure(.cannotOpen(code: code, message: message))
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, busyMs)
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            return .failure(.cannotPrepare(code: sqlite3_extended_errcode(db), message: String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        return body(db)
    }

    private static let rowLimit = 200_000

    private static func rows(_ db: OpaquePointer, _ sql: String, _ binds: [String], project: (([String: Any]) -> [String: Any])? = nil) -> Result<[[String: Any]], ReadFailure> {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepared == SQLITE_OK, let stmt else {
            let failure = ReadFailure.cannotPrepare(code: prepared == SQLITE_OK ? prepared : sqlite3_extended_errcode(db), message: String(cString: sqlite3_errmsg(db)))
            if let stmt { sqlite3_finalize(stmt) }
            return .failure(failure)
        }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            b.withCString { p in
                _ = sqlite3_bind_text64(stmt, Int32(i + 1), p, UInt64(b.utf8.count),
                                       unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
            }
        }
        var rows: [[String: Any]] = []
        let cols = Int(sqlite3_column_count(stmt))
        let names = (0..<cols).map { String(cString: sqlite3_column_name(stmt, Int32($0))) }
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                // A read that stopped part-way is not a shorter answer to the same question. The rows it did
                // get are returned to nobody: a caller that took them would report a total missing whatever
                // came after the failure, which is the shape this whole type exists to prevent.
                return .failure(.interrupted(code: sqlite3_extended_errcode(db), message: String(cString: sqlite3_errmsg(db)), rowsSoFar: rows.count))
            }
            guard rows.count < rowLimit else { return .failure(.rowLimitExceeded(limit: rowLimit)) }
            var row: [String: Any] = [:]
            for c in 0..<cols {
                switch sqlite3_column_type(stmt, Int32(c)) {
                case SQLITE_INTEGER: row[names[c]] = Int(sqlite3_column_int64(stmt, Int32(c)))
                case SQLITE_FLOAT: row[names[c]] = sqlite3_column_double(stmt, Int32(c))
                case SQLITE_TEXT:
                    // SQLite text can contain NUL bytes. C-string decoding stopped there and silently
                    // cut off session titles and stored content even though SQLite returned the whole value.
                    if let p = sqlite3_column_text(stmt, Int32(c)) {
                        let bytes = UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(stmt, Int32(c))))
                        row[names[c]] = String(decoding: bytes, as: UTF8.self)
                    }
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(stmt, Int32(c)))
                    if count == 0 { row[names[c]] = Data() }
                    else if let p = sqlite3_column_blob(stmt, Int32(c)) { row[names[c]] = Data(bytes: p, count: count) }
                default: break
                }
            }
            rows.append(project?(row) ?? row)
        }
        return .success(rows)
    }

    /// The rows, with every failure read as none. For callers whose answer does not change with the reason —
    /// a count, a supplementary column, a table listing. A caller that falls back to a *different source* on
    /// an empty result must use `read` instead. One attempt on a busy database, as it always made: a scan
    /// asks these alongside every store's main read, and a lock that outlived each of them would otherwise
    /// cost the retry budget several times over for numbers nobody branches on.
    static func query(path: String, sql: String, binds: [String] = [], patience: Patience = .once) -> [[String: Any]] {
        (try? read(path: path, sql: sql, binds: binds, patience: patience).get()) ?? []
    }

    static func tables(path: String) -> [String] {
        query(path: path, sql: "SELECT name FROM sqlite_master WHERE type='table'").compactMap { $0["name"] as? String }
    }

    /// The last read of each database that did not go the ordinary way — retried, read another way, missing
    /// a column, or not read at all — and when, for the diagnostic report.
    ///
    /// What Q21 lacked. The 09-20 read that failed left nothing behind but its consequence in the cache, and
    /// the store read normally again within the hour (the diagnosis itself would have seen to that: a
    /// read-write `sqlite3` on the file leaves a `-shm` and an empty `-wal` beside it, after which the read-only
    /// open succeeds), so the cause had to be reconstructed from a stray `ls`. A read that answers only through
    /// a fallback changes nothing on screen, and it is the one record of the store's state at that moment.
    /// A plain global with a lock, for the reason `GuardedIO.Recorder` gives: the readers are synchronous.
    final class Journal: @unchecked Sendable {
        struct Entry: Sendable, Hashable {
            var at: Date
            var note: String
        }
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        /// Keeps `answer`'s note, if it has one. A read that went the ordinary way leaves the last note standing:
        /// the report is for what happened, and the time beside it says how long ago.
        func record(_ answer: Answer, for path: String, at date: Date = Date()) {
            guard let note = answer.note else { return }
            lock.lock(); defer { lock.unlock() }
            entries[path] = Entry(at: date, note: note)
        }

        func entry(for path: String) -> Entry? {
            lock.lock(); defer { lock.unlock() }
            return entries[path]
        }

        /// Every path with a note, oldest first.
        var all: [(path: String, entry: Entry)] {
            lock.lock(); defer { lock.unlock() }
            return entries.map { ($0.key, $0.value) }.sorted { $0.entry.at < $1.entry.at }
        }
    }

    static let journal = Journal()
}
