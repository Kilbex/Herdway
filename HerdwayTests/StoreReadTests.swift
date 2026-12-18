import Testing
import Foundation
import SQLite3
@testable import Herdway

// Q21: why Codex's `state_5.sqlite` could not be read on 2026-09-20, and what a read now does about each way an
// agent's database can refuse one.
//
// The evidence, for the record. At 03:07:06 on 09-20 — 80 s after the scan whose cache held 1,686 Codex records
// with the folder walk's signature — `ls -la ~/.codex/*.sqlite*` listed `state_5.sqlite` (last written 02:15)
// with no `-wal` and no `-shm`; the same was listed at 00:09 on 09-19. Stock SQLite, which Codex bundles, deletes
// both when its last connection closes, and Codex's sqlx pool closes every connection after ten idle minutes.
// The system library Herdway links refuses a read-only connection to exactly that file: `prepare` answers
// SQLITE_CANTOPEN (14) in under 1 ms — reproduced with the same flags on a copy of this Mac's database, and by
// Apple's own `sqlite3 -readonly`. The other three candidates are ruled out for that morning: the walked rollouts
// were all under `~/.codex/sessions`, so `CODEX_HOME` named the folder the database was in; `_sqlx_migrations`
// records no migration between 09-17 09:58 UTC and today; and a WAL reader is not blocked by Codex's writers
// (only an exclusive *file* lock blocks it, which Codex's settings never take outside a 6 ms last-close
// checkpoint). The 09-23 sweep added the immutable read that answers the missing-sidecar case; these tests hold
// the rest: a log with commits in it is never read around, a busy store is asked again, a schema is read in the
// same snapshot as its rows, and every read that did not go the ordinary way is written down.

// MARK: - Fixtures (system library, in process)

private func exec(_ db: OpaquePointer?, _ sql: String) {
    #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(sql): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "")")
}

private let threadsSchema = """
    CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
      tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cli_version TEXT NOT NULL DEFAULT '');
    """

private func insertThreads(_ db: OpaquePointer?, from start: Int, count: Int) {
    let now = Int(Date().timeIntervalSince1970)
    exec(db, "BEGIN")
    for i in start..<(start + count) {
        exec(db, "INSERT INTO threads (id, rollout_path, created_at, updated_at, source, cwd, title, model, cli_version) VALUES ('t\(i)', '/tmp/rollout-\(i).jsonl', \(now - i), \(now - i), 'vscode', '/work/SampleApp', 'A thread', 'gpt-6-astra', '0.155.0')")
    }
    exec(db, "COMMIT")
}

/// Codex's thread index in the state 09-20 found it in: WAL mode, every row checkpointed into the main file, no
/// `-wal` and no `-shm` — what stock SQLite leaves when Codex's pool has let go. The system library keeps its
/// sidecars on close, so they are removed by hand, after a TRUNCATE checkpoint has put every row in the file.
private func walStoreWithoutSidecars(in dir: URL, name: String = "state_5.sqlite", rows: Int) throws -> URL {
    let url = dir.appending(path: name)
    var db: OpaquePointer?
    #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    exec(db, "PRAGMA journal_mode=WAL")
    exec(db, threadsSchema)
    insertThreads(db, from: 0, count: rows)
    exec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
    sqlite3_close(db)
    try? FileManager.default.removeItem(atPath: url.path + "-wal")
    try? FileManager.default.removeItem(atPath: url.path + "-shm")
    let header = try Data(contentsOf: url).prefix(20)
    #expect(header.count == 20 && header[18] == 2, "the fixture must be a WAL-mode file")
    return url
}

/// A WAL store whose `-wal` holds `logged` rows the main file does not (its `inMain` rows are checkpointed), with
/// no `-shm`, in a folder this process may not write — so SQLite may not build the index the log needs, and
/// reading the main file alone would answer `inMain` rows as if they were all. The files are copied while the
/// writer still holds its log open: a clean close would checkpoint the rows into the main file. The caller
/// makes the folder writable again.
private func walStoreWithUncheckpointedRows(in dir: URL, inMain: Int, logged: Int) throws -> (db: URL, folder: URL) {
    let work = dir.appending(path: "writer")
    let store = dir.appending(path: "store")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    let live = work.appending(path: "state_5.sqlite")
    var db: OpaquePointer?
    #expect(sqlite3_open_v2(live.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    exec(db, "PRAGMA journal_mode=WAL")
    exec(db, threadsSchema)
    insertThreads(db, from: 0, count: inMain)
    exec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
    exec(db, "PRAGMA wal_autocheckpoint=0")
    insertThreads(db, from: inMain, count: logged)
    let copy = store.appending(path: "state_5.sqlite")
    try Data(contentsOf: live).write(to: copy)
    try Data(contentsOf: URL(fileURLWithPath: live.path + "-wal")).write(to: URL(fileURLWithPath: copy.path + "-wal"))
    sqlite3_close(db)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.path)
    return (copy, store)
}

private func makeWritable(_ folder: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
}

/// A rollback-journal store, for a lock the WAL format would not let a writer hold against a reader.
private func rollbackStore(in dir: URL, columns: String = "id TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER, cwd TEXT, model TEXT", rows: Int = 3) -> URL {
    let url = dir.appending(path: "store.db")
    var db: OpaquePointer?
    #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    exec(db, "PRAGMA journal_mode=DELETE")
    exec(db, "CREATE TABLE threads (\(columns))")
    for i in 0..<rows { exec(db, "INSERT INTO threads (id, rollout_path, created_at, updated_at, cwd) VALUES ('t\(i)', '/r/\(i)', 1, 1, '/w')") }
    sqlite3_close(db)
    return url
}

/// A second connection holding an exclusive lock until told to let go. SQLite keeps its own account of the
/// locks connections in one process hold on one file, so a reader in this process is refused exactly as one in
/// another would be.
private final class LockHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?
    init(_ url: URL) {
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        exec(db, "BEGIN EXCLUSIVE")
    }
    func release() {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        exec(db, "COMMIT")
        sqlite3_close(db)
        self.db = nil
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

// MARK: - A write-ahead-log index the reader may not have

@Suite(.sandboxedWrites)
struct WalIndexRefusalTests {
    /// The 09-20 state, held at the level the finding was about: Codex's own threads, with their project and
    /// model, rather than the walk's rollout files with neither — and a note saying how they were read.
    @Test func aCodexStoreWhoseAgentHasLetGoYieldsItsOwnThreads() throws {
        let home = TestSandbox.tempDirectory("q21-codex-home")
        let db = try walStoreWithoutSidecars(in: home, rows: 1)
        let rollouts = home.appending(path: "sessions/2026/09/20")
        try FileManager.default.createDirectory(at: rollouts, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: rollouts.appending(path: "rollout-2026-09-20T03-05-46-\(UUID().uuidString).jsonl"))

        let found = CodexSessions.threads(cutoff: Date().addingTimeInterval(-86_400), home: home)
        #expect(found.threads.count == 1)
        #expect(found.threads.first?.cwd == "/work/SampleApp", "the database's project, not the walk's empty one")
        #expect(found.threads.first?.model == "gpt-6-astra")
        #expect(found.threads.first?.source == "vscode", "the walk writes \"cli\" into every record it builds")
        #expect(found.depth.degraded == nil)
        #expect(!FileManager.default.fileExists(atPath: db.path + "-shm"), "a read-only read created a shared-memory file")
        let note = try #require(SQLite.journal.entry(for: db.path)?.note)
        #expect(note.contains("main file alone") && note.contains("checkpointed") && !note.contains("SQLite 14"))
    }

    @Test func aWriterReturningDuringACheckpointedReadUsesTheLiveWAL() throws {
        let db = try walStoreWithoutSidecars(in: TestSandbox.tempDirectory("returning-writer"), rows: 1)
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        let result = SQLite.projected(path: db.path, sql: "SELECT COUNT(*) AS n FROM threads", patience: .once) { row in
            if writer == nil {
                #expect(sqlite3_open_v2(db.path, &writer, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
                insertThreads(writer, from: 1, count: 1)
            }
            return row
        }
        #expect(try result.get().first?["n"] as? Int == 2)
    }

    /// Reading the main file alone is right only when no log beside it holds a commit. Here one holds 200 rows
    /// the main file lacks, and the main file alone answers 10 — a shorter answer that looks complete, the shape
    /// Q21 was. The copy is read instead, and nothing is created beside the store.
    @Test func aWriteAheadLogWithCommitsIsReadFromACopyNotReadAround() throws {
        let (db, folder) = try walStoreWithUncheckpointedRows(in: TestSandbox.tempDirectory("q21-wal-frames"), inMain: 10, logged: 200)
        defer { makeWritable(folder) }

        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(SQLite.immutableURI(db.path), &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK)
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM threads", -1, &stmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(stmt, 0) == 10, "the fixture has to be the case where the main file alone is short")
        sqlite3_finalize(stmt)
        sqlite3_close(handle)

        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads")
        #expect((try? answer.result.get())?.count == 210)
        guard case .snapshot(let refused) = answer.route else { Issue.record("expected a read of a copy, got \(answer.route)"); return }
        #expect(refused.code & 0xFF == SQLITE_CANTOPEN)
        #expect(!FileManager.default.fileExists(atPath: db.path + "-shm"))
        #expect(answer.note?.contains("private copy") == true)
    }

    /// No silent empty — or silently short — success: a copy that cannot be taken leaves a failure that names the
    /// ordinary read's call and code first, and what else was tried after.
    @Test func aCopyThatCannotBeTakenIsAFailureNotTheMainFilesShorterAnswer() throws {
        let (db, folder) = try walStoreWithUncheckpointedRows(in: TestSandbox.tempDirectory("q21-no-copy"), inMain: 10, logged: 20)
        defer { makeWritable(folder) }
        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads", patience: SQLite.Patience(snapshotLimitBytes: 0))
        guard case .failure(let failure) = answer.result else { Issue.record("a store that was not read answered with rows"); return }
        guard case .exhausted(let first, let tried) = failure else { Issue.record("expected the fallbacks to be named, got \(failure)"); return }
        #expect(first.code & 0xFF == SQLITE_CANTOPEN)
        #expect(failure.code == first.code, "the code T42 reports is the ordinary read's")
        #expect(failure.clause.hasPrefix(first.clause))
        #expect(tried.first?.contains("a private copy was not taken") == true)
        #expect(!failure.clause.contains(db.path), "a clause carries no path")
    }

    /// A copy is only an answer if what was copied was one file at one moment.
    @Test func aStoreThatChangesWhileItIsCopiedIsNotRead() throws {
        let (db, folder) = try walStoreWithUncheckpointedRows(in: TestSandbox.tempDirectory("q21-copy-race"), inMain: 10, logged: 20)
        defer { makeWritable(folder) }
        let wal = db.path + "-wal"
        let touch = SQLite.Patience(afterSnapshotCopy: {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: wal)
        })
        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads", patience: touch)
        guard case .failure(let failure) = answer.result else { Issue.record("a copy taken across a write was read"); return }
        #expect(failure.clause.contains("changed while a private copy was being taken"))
    }

    /// A log truncated by a checkpoint carries no row, so it is no reason to copy anything.
    @Test func anEmptyWriteAheadLogIsNoReasonToCopy() throws {
        let dir = TestSandbox.tempDirectory("q21-empty-wal")
        let db = try walStoreWithoutSidecars(in: dir, rows: 4)
        try Data().write(to: URL(fileURLWithPath: db.path + "-wal"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { makeWritable(dir) }
        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads")
        #expect((try? answer.result.get())?.count == 4)
        guard case .immutable = answer.route else { Issue.record("expected the main file to be read alone, got \(answer.route)"); return }
    }

    /// A rollback journal with something in it means the main file may hold pages of a transaction that never
    /// committed. Neither way around the library's locks is taken then; the refusal is reported as it came. A hot
    /// journal is refused by the library itself, as READONLY_ROLLBACK (measured: 776, "attempt to write a
    /// readonly database" — which the primary code 8 alone would not have told apart from the index refusals);
    /// one with a zeroed header is not hot, and the file is refused its index instead, which is where the
    /// reader's own guard has to hold.
    @Test func aRollbackJournalWithContentIsNeverReadAround() throws {
        for (fill, expected) in [(UInt8(0xD9), Int32(8 | (3 << 8))), (UInt8(0), SQLITE_CANTOPEN)] {
            let dir = TestSandbox.tempDirectory("q21-journal-\(fill)")
            let db = try walStoreWithoutSidecars(in: dir, rows: 2)
            try Data(repeating: fill, count: 512).write(to: URL(fileURLWithPath: db.path + "-journal"))
            let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads")
            guard case .failure(let failure) = answer.result else { Issue.record("a store beside a rollback journal was read around its locks"); continue }
            #expect(failure.code == expected, "\(failure.clause)")
            if case .exhausted = failure { Issue.record("no fallback should have been tried: \(failure.clause)") }
        }
    }
}

// MARK: - A busy store is asked again, within a budget

@Suite(.sandboxedWrites)
struct BusyStoreTests {
    /// Deterministic rather than timed: the lock is released by the hook the read calls between attempts.
    @Test func aLockReleasedBetweenAttemptsIsReadOnTheNextOne() {
        let db = rollbackStore(in: TestSandbox.tempDirectory("q21-busy-released"))
        let holder = LockHolder(db)
        defer { holder.release() }
        let patience = SQLite.Patience(busyTimeoutMs: 20, pauses: [0], budget: 10, beforeRetry: { _ in holder.release() })
        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads", patience: patience)
        #expect((try? answer.result.get())?.count == 3)
        guard case .retried(let attempts, let first) = answer.route else { Issue.record("expected a retried read, got \(answer.route)"); return }
        #expect(attempts == 2)
        #expect(first.code & 0xFF == SQLITE_BUSY)
        #expect(answer.note?.contains("answered on attempt 2") == true)
        #expect(SQLite.journal.entry(for: db.path)?.note.contains("SQLite 5") == true)
    }

    @Test func aLockThatOutlastsEveryAttemptIsReportedWithThem() {
        let db = rollbackStore(in: TestSandbox.tempDirectory("q21-busy-held"))
        let holder = LockHolder(db)
        defer { holder.release() }
        let retries = Counter()
        let patience = SQLite.Patience(busyTimeoutMs: 10, pauses: [0.001, 0.001], budget: 10, beforeRetry: { _ in retries.increment() })
        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads", patience: patience)
        guard case .failure(let failure) = answer.result else { Issue.record("a locked store answered"); return }
        #expect(failure.code == SQLITE_BUSY)
        #expect(failure.clause.hasPrefix("did not accept the query (SQLite 5: database is locked)"), "which call, which code: \(failure.clause)")
        #expect(failure.clause.contains("each of 3 attempts"))
        #expect(retries.value == 2)
    }

    /// The budget is a ceiling on the whole read, not on one wait: a pause that would cross it is not taken.
    @Test func noRetryStartsPastTheBudget() {
        let db = rollbackStore(in: TestSandbox.tempDirectory("q21-busy-budget"))
        let holder = LockHolder(db)
        defer { holder.release() }
        let retries = Counter()
        let patience = SQLite.Patience(busyTimeoutMs: 10, pauses: [5, 5], budget: 1, beforeRetry: { _ in retries.increment() })
        let answer = SQLite.answer(path: db.path, sql: "SELECT id FROM threads", patience: patience)
        guard case .failure(let failure) = answer.result else { Issue.record("a locked store answered"); return }
        #expect(retries.value == 0)
        if case .cannotPrepare(let code, _) = failure { #expect(code == SQLITE_BUSY) } else { Issue.record("one attempt reports as one: \(failure)") }
    }

    /// The column list is read in the same attempt as the rows. `selectList` asked on a connection of its own, and
    /// a busy refusal there sent the full list to a schema without `model`: a lock released a moment later still
    /// failed the read with "no such column".
    @Test func aBusySchemaReadIsRetriedWithItsRowsNotReplacedByTheFullList() {
        let db = rollbackStore(in: TestSandbox.tempDirectory("q21-busy-schema"), columns: "id TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER, cwd TEXT")
        let holder = LockHolder(db)
        defer { holder.release() }
        let patience = SQLite.Patience(busyTimeoutMs: 20, pauses: [0], budget: 10, beforeRetry: { _ in holder.release() })
        let answer = SQLite.answer(columns: ["id", "rollout_path", "cwd", "model"], required: ["id", "rollout_path"], from: "threads",
                                   path: db.path, patience: patience)
        let rows = (try? answer.result.get()) ?? []
        #expect(rows.count == 3)
        #expect(rows.first?["model"] == nil)
        #expect(answer.missingColumns == ["model"])
    }
}

// MARK: - A schema that is not the one the reader was written against

@Suite(.sandboxedWrites)
struct SchemaDriftTests {
    @Test func aColumnAnOlderSchemaLacksIsReadAsEmptyAndNamed() throws {
        let db = rollbackStore(in: TestSandbox.tempDirectory("q21-old-schema"), columns: "id TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER, cwd TEXT")
        let rows = try CodexSessions.threadRows(db: db.path, cutoff: Date(timeIntervalSince1970: 0)).get()
        #expect(rows.count == 3)
        #expect(rows.first?["cwd"] as? String == "/w")
        let note = try #require(SQLite.journal.entry(for: db.path)?.note)
        #expect(note.contains("model") && note.contains("thread_source"), "the report names what the schema lacks: \(note)")
    }

    /// A row without its rollout path is no thread at all. Read as NULL, every row was dropped one by one and the
    /// walk ran under a note about dates; now the schema is refused with the column named.
    @Test func aRequiredColumnMissingIsAFailureThatNamesIt() {
        let db = rollbackStore(in: TestSandbox.tempDirectory("q21-no-rollout-path"), columns: "id TEXT, created_at INTEGER, updated_at INTEGER, cwd TEXT", rows: 0)
        switch CodexSessions.threadRows(db: db.path, cutoff: Date(timeIntervalSince1970: 0)) {
        case .success(let rows): Issue.record("a schema without rollout_path answered with \(rows.count) rows")
        case .failure(let f):
            if case .cannotPrepare(let code, let message) = f {
                #expect(code == SQLITE_ERROR)
                #expect(message.contains("threads.rollout_path"))
            } else { Issue.record("expected the schema to be refused, got \(f)") }
        }
    }

    /// Codex creates the file before its first migration; a read in between meets no table at all.
    @Test func aStoreWithNoThreadsTableIsAFailureNotAnEmptyAnswer() throws {
        let db = TestSandbox.tempDirectory("q21-no-table").appending(path: "state_5.sqlite")
        try Data().write(to: db)
        switch CodexSessions.threadRows(db: db.path, cutoff: Date(timeIntervalSince1970: 0)) {
        case .success: Issue.record("a file with no threads table answered as a store with no threads")
        case .failure(let f): #expect(f.clause.contains("no such table: threads"))
        }
    }
}

// MARK: - What the report says

@Suite struct StoreReadWordingTests {
    @Test func anExtendedCodeIsNamedBesideItsPrimaryOne() {
        #expect(SQLite.ReadFailure.cannotOpen(code: 1288, message: "m").clause == "could not be opened (SQLite 8, extended 1288: m)")
        #expect(SQLite.ReadFailure.cannotOpen(code: 14, message: "m").clause == "could not be opened (SQLite 14: m)")
    }

    /// T42's report — which call failed, with which code — is the ordinary read's, whatever was tried after it.
    @Test func anExhaustedReadKeepsTheOrdinaryReadsCallAndCode() {
        let f = SQLite.ReadFailure.exhausted(.cannotPrepare(code: 5, message: "database is locked"), tried: ["refused the same way on each of 3 attempts over 1.9 s"])
        #expect(f.code == 5)
        #expect(f.clause == "did not accept the query (SQLite 5: database is locked); refused the same way on each of 3 attempts over 1.9 s")
        let note = CodexSessions.degradedNote(f, threads: 2)
        #expect(note.contains("SQLite 5") && note.contains("3 attempts") && note.contains("rescan"))
    }

    /// Only a refused write-ahead-log index is read around. PROTOCOL has already waited ten seconds inside the
    /// library; READONLY_ROLLBACK is a hot journal; NOTADB and IOERR_READ are the file itself.
    @Test func onlyAWalIndexRefusalIsReadAround() {
        func around(_ code: Int32) -> Bool { SQLite.ReadFailure.cannotPrepare(code: code, message: "").refusedWalIndex }
        #expect(around(SQLITE_CANTOPEN))
        #expect(around(8 | (5 << 8)), "READONLY_CANTINIT")
        #expect(around(8 | (1 << 8)), "READONLY_RECOVERY")
        #expect(around(10 | (18 << 8)), "IOERR_SHMOPEN")
        #expect(!around(8 | (3 << 8)), "READONLY_ROLLBACK")
        #expect(!around(SQLITE_PROTOCOL))
        #expect(!around(SQLITE_NOTADB))
        #expect(!around(10 | (1 << 8)), "IOERR_READ")
        #expect(!around(SQLITE_BUSY))
    }

    @Test func aReadThatWentAnotherWayIsWrittenDownWithWhenAndNoHomePath() {
        let journal = SQLite.Journal()
        let rescued = SQLite.Answer(result: .success([]), route: .immutable(after: .cannotPrepare(code: 14, message: "unable to open database file")))
        journal.record(rescued, for: "/Users/someone/.codex/state_5.sqlite", at: Date(timeIntervalSince1970: 1_789_895_146))
        let lines = DiagnosticReport.databaseReads(journal.all, home: "/Users/someone")
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix("~/.codex/state_5.sqlite · ") == true)
        #expect(lines.first?.contains("main file alone") == true && lines.first?.contains("SQLite 14") == true)

        var input = DiagnosticReportInput()
        input.databaseReads = lines
        let text = DiagnosticReport.render(input)
        #expect(text.contains("Databases   reads that did not go the ordinary way, latest per file:"))
        #expect(text.contains("  · ~/.codex/state_5.sqlite · "))
        #expect(!text.contains("/Users/someone"))
        #expect(DiagnosticReport.render(DiagnosticReportInput()).contains("Databases   every read went the ordinary way since launch"),
                "every section on every machine")
    }

    /// The journal is for what happened: an ordinary read neither adds a line nor erases the last one, and an
    /// agent that is not installed is not news.
    @Test func anOrdinaryReadLeavesTheLastNoteStanding() {
        let journal = SQLite.Journal()
        journal.record(SQLite.Answer(result: .success([])), for: "/x.db")
        #expect(journal.entry(for: "/x.db") == nil)
        journal.record(SQLite.Answer(result: .failure(.cannotOpen(code: 14, message: "unable to open database file"))), for: "/x.db")
        journal.record(SQLite.Answer(result: .success([])), for: "/x.db")
        #expect(journal.entry(for: "/x.db")?.note.hasPrefix("not read: it could not be opened (SQLite 14") == true)
        journal.record(SQLite.Answer(result: .failure(.missing)), for: "/y.db")
        #expect(journal.entry(for: "/y.db") == nil)
    }
}
