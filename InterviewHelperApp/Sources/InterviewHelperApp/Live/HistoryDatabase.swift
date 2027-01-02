import Darwin
import Foundation
import NoteCore
import SQLite3

/// Connections are short-lived and only opened while the history writer holds its lock.
struct HistoryDatabase: Sendable {
    enum Failure: Error { case unavailable, schema, invalidEvent, missingSession }
    let root: URL

    private static let schema = """
        CREATE TABLE sessions (
            s TEXT PRIMARY KEY, started_utc_ms INTEGER NOT NULL, ended_utc_ms INTEGER,
            last_commit_utc_ms INTEGER NOT NULL, state TEXT NOT NULL
                CHECK (state IN ('open', 'complete', 'interrupted')),
            last_event INTEGER NOT NULL DEFAULT 0, deletion_pending INTEGER NOT NULL DEFAULT 0,
            provider TEXT NOT NULL, locale TEXT NOT NULL DEFAULT 'ja-JP', payload BLOB NOT NULL
        );
        CREATE INDEX session_order ON sessions(started_utc_ms DESC, s DESC);
        CREATE TABLE events (
            s TEXT NOT NULL REFERENCES sessions(s) ON DELETE CASCADE,
            event_no INTEGER NOT NULL CHECK (event_no > 0), payload BLOB NOT NULL,
            PRIMARY KEY (s, event_no)
        );
        CREATE TABLE segments (
            s TEXT NOT NULL REFERENCES sessions(s) ON DELETE CASCADE,
            seq INTEGER NOT NULL CHECK(seq > 0),
            start_us INTEGER NOT NULL CHECK(start_us >= 0),
            end_us INTEGER NOT NULL CHECK(end_us > start_us),
            raw_text TEXT NOT NULL CHECK(length(trim(raw_text)) > 0),
            PRIMARY KEY(s, seq)
        );
        CREATE INDEX timeline_order ON segments(s, start_us, seq);
        CREATE TABLE supersessions (
            s TEXT NOT NULL, old_seq INTEGER NOT NULL, new_seq INTEGER NOT NULL CHECK(new_seq > old_seq),
            PRIMARY KEY(s, old_seq),
            FOREIGN KEY(s, old_seq) REFERENCES segments(s, seq) ON DELETE CASCADE,
            FOREIGN KEY(s, new_seq) REFERENCES segments(s, seq) ON DELETE CASCADE
        );
        CREATE TABLE questions (
            s TEXT NOT NULL REFERENCES sessions(s) ON DELETE CASCADE,
            q INTEGER NOT NULL CHECK(q > 0), start_us INTEGER NOT NULL CHECK(start_us >= 0),
            end_us INTEGER NOT NULL CHECK(end_us > start_us), PRIMARY KEY(s, q)
        );
        CREATE TABLE question_parts (
            s TEXT NOT NULL, q INTEGER NOT NULL, position INTEGER NOT NULL, seq INTEGER NOT NULL,
            PRIMARY KEY(s, q, position), UNIQUE(s, q, seq),
            FOREIGN KEY(s, q) REFERENCES questions(s, q) ON DELETE CASCADE,
            FOREIGN KEY(s, seq) REFERENCES segments(s, seq) ON DELETE CASCADE
        );
        CREATE TABLE selections (
            s TEXT NOT NULL, event_no INTEGER NOT NULL, q INTEGER, source TEXT NOT NULL
                CHECK(source IN ('agy', 'local', 'manual', 'no_hit')),
            note_revision INTEGER NOT NULL CHECK(note_revision >= 0),
            note_id TEXT CHECK((note_id IS NULL) = (source = 'no_hit')),
            elapsed_us INTEGER NOT NULL CHECK(elapsed_us >= 0),
            PRIMARY KEY(s, event_no),
            FOREIGN KEY(s, event_no) REFERENCES events(s, event_no) ON DELETE CASCADE,
            FOREIGN KEY(s, q) REFERENCES questions(s, q) ON DELETE CASCADE
        );
        CREATE INDEX selection_question ON selections(s, q);
        CREATE TABLE published_cleanup (
            s TEXT PRIMARY KEY REFERENCES sessions(s) ON DELETE CASCADE,
            payload BLOB NOT NULL
        );
        PRAGMA user_version = 1;
        """

    func validate() throws {
        try withConnection { try validateSchema($0) }
    }

    func create(_ session: HistorySession) throws {
        try withConnection { db in
            let sql = """
                INSERT INTO sessions(s, started_utc_ms, last_commit_utc_ms, state, payload, provider)
                VALUES (?1, ?2, ?2, 'open', ?3, ?4)
                """
            try db.execute(sql, [.text(session.id.uuidString), .int(Self.millis(session.startedAt)), .data(try encode(session)), .text((session.selectedProvider ?? session.provider).rawValue)])
        }
    }

    func update(_ session: HistorySession) throws {
        try withConnection { db in
            let state = session.interrupted == true ? "interrupted" : session.endedAt == nil ? "open" : "complete"
            try db.execute("""
                UPDATE sessions SET ended_utc_ms = ?2, state = ?3, payload = ?4, provider = ?5
                WHERE s = ?1 AND state = 'open'
                """, [.text(session.id.uuidString), session.endedAt.map { .int(Self.millis($0)) } ?? .null,
                      .text(state), .data(try encode(session)), .text((session.selectedProvider ?? session.provider).rawValue)])
            guard sqlite3_changes(db.handle) == 1 else { throw Failure.missingSession }
        }
    }

    func append(_ event: HistoryEvent, sessionID: UUID, sequence: UInt64) throws {
        guard let number = Int64(exactly: sequence), number < .max else { throw Failure.invalidEvent }
        let id = Binding.text(sessionID.uuidString)
        try withConnection { db in
            try db.transaction {
                let watermark = try db.integer("SELECT last_event FROM sessions WHERE s = ?1 AND state = 'open'", [id])
                guard let watermark else { throw Failure.missingSession }
                if number < watermark { return }
                guard number == watermark else { throw Failure.invalidEvent }
                try db.execute("INSERT INTO events(s, event_no, payload) VALUES (?1, ?2, ?3)",
                               [id, .int(number + 1), .data(try encode(event))])
                try project(event, into: db, sessionID: id, eventNumber: number + 1)
                try db.execute("UPDATE sessions SET last_event = ?2, last_commit_utc_ms = ?3 WHERE s = ?1",
                               [id, .int(number + 1), .int(Self.millis(Date()))])
            }
        }
    }

    private func project(_ event: HistoryEvent, into db: Connection, sessionID: Binding, eventNumber: Int64) throws {
        switch event {
        case .segment(let segment):
            guard let seq = segment.acceptanceSequence.flatMap(Int64.init(exactly:)),
                  let start = segment.startMicros, let end = segment.endMicros else { throw Failure.invalidEvent }
            try db.execute("INSERT INTO segments VALUES (?1, ?2, ?3, ?4, ?5)",
                           [sessionID, .int(seq), .int(start), .int(end), .text(segment.text)])
            for previous in segment.replaces ?? [] {
                guard let old = Int64(exactly: previous) else { throw Failure.invalidEvent }
                try db.execute("INSERT INTO supersessions VALUES (?1, ?2, ?3)", [sessionID, .int(old), .int(seq)])
            }
        case .question(let question):
            guard let q = Int64(exactly: question.number) else { throw Failure.invalidEvent }
            try db.execute("INSERT INTO questions VALUES (?1, ?2, ?3, ?4)",
                           [sessionID, .int(q), .int(question.startMicros), .int(question.endMicros)])
            for (position, member) in question.members.enumerated() {
                guard let seq = Int64(exactly: member) else { throw Failure.invalidEvent }
                try db.execute("INSERT INTO question_parts VALUES (?1, ?2, ?3, ?4)",
                               [sessionID, .int(q), .int(Int64(position)), .int(seq)])
            }
        case .match(let match):
            let source: String
            switch match.method {
            case .agy: source = "agy"
            case .local: source = "local"
            case .manual: source = "manual"
            case .noHit: source = "no_hit"
            }
            guard let revision = match.noteRevision.flatMap(Int64.init(exactly:)),
                  let elapsed = match.elapsedMicros else { throw Failure.invalidEvent }
            let question = match.questionNumber.flatMap(Int64.init(exactly:)).map(Binding.int) ?? .null
            try db.execute("INSERT INTO selections VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                           [sessionID, .int(eventNumber), question, .text(source), .int(revision),
                            match.noteID.map(Binding.text) ?? .null, .int(elapsed)])
        }
    }

    func saveCleanup(_ cleanup: HistoryCleanup, sessionID: UUID) throws {
        try withConnection { db in
            try db.execute("""
                INSERT INTO published_cleanup(s, payload)
                SELECT s, ?2 FROM sessions WHERE s = ?1 AND state != 'open' AND deletion_pending = 0
                ON CONFLICT(s) DO UPDATE SET payload = excluded.payload
                """, [.text(sessionID.uuidString), .data(try encode(cleanup))])
            guard sqlite3_changes(db.handle) == 1 else { throw Failure.missingSession }
        }
    }

    func sessions() throws -> [HistorySession] {
        try withConnection { db in
            try db.decodedSessions(
                "SELECT payload, last_commit_utc_ms FROM sessions WHERE deletion_pending = 0 ORDER BY started_utc_ms DESC, s DESC",
                []
            )
        }
    }

    func detail(_ id: UUID) throws -> HistoryDetail {
        try withConnection { db in
            let arguments: [Binding] = [.text(id.uuidString)]
            let sessions = try db.decodedSessions(
                "SELECT payload, last_commit_utc_ms FROM sessions WHERE s = ?1 AND deletion_pending = 0",
                arguments
            )
            guard let session = sessions.first else { throw Failure.missingSession }
            let events: [HistoryEvent] = try db.decoded("SELECT payload FROM events WHERE s = ?1 ORDER BY event_no", arguments)
            let cleanup: [HistoryCleanup] = try db.decoded("SELECT payload FROM published_cleanup WHERE s = ?1", arguments)
            return HistoryDetail(session: session, events: events, cleanup: cleanup.first)
        }
    }

    func expirableCount(before cutoff: Date) throws -> Int {
        try withConnection { db in
            Int(try db.integer("""
                SELECT count(*) FROM sessions WHERE deletion_pending = 0 AND state != 'open'
                    AND coalesce(ended_utc_ms, last_commit_utc_ms) <= ?1
                """, [.int(Self.millis(cutoff))]) ?? 0)
        }
    }

    func delete(_ id: UUID) throws {
        try purge("UPDATE sessions SET deletion_pending = 1 WHERE s = ?1 AND state != 'open'", [.text(id.uuidString)])
    }

    func deleteAll() throws {
        try purge("UPDATE sessions SET deletion_pending = 1 WHERE state != 'open'", [])
    }

    func expire(before cutoff: Date) throws {
        try purge("""
            UPDATE sessions SET deletion_pending = 1 WHERE state != 'open'
                AND coalesce(ended_utc_ms, last_commit_utc_ms) <= ?1
            """, [.int(Self.millis(cutoff))])
    }

    func purgePending() throws {
        try withConnection { try purgePending($0) }
    }

    private func purge(_ sql: String, _ arguments: [Binding]) throws {
        try withConnection { db in
            try db.execute(sql, arguments)
            try purgePending(db)
        }
    }

    private func purgePending(_ db: Connection) throws {
        try db.execute("DELETE FROM sessions WHERE deletion_pending = 1")
        if sqlite3_changes(db.handle) > 0 { try db.execute("PRAGMA wal_checkpoint(TRUNCATE)") }
    }

    private func encode(_ value: some Encodable) throws -> Data {
        try JSONEncoder().encode(value)
    }

    private static func millis(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }

    private func withConnection<Value>(_ operation: (Connection) throws -> Value) throws -> Value {
        let path = root.appendingPathComponent("history.sqlite3").path
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let file = path + suffix
            var info = stat()
            if lstat(file, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
            } else if errno != ENOENT {
                throw Failure.unavailable
            }
        }
        // SQLite derives the WAL and shared-memory permissions from the database.
        let descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable }
        close(descriptor)

        let db = try Connection(path: path)
        try db.execute("PRAGMA foreign_keys = ON; PRAGMA synchronous = FULL; PRAGMA temp_store = MEMORY; PRAGMA secure_delete = ON")
        guard try db.integer("PRAGMA foreign_keys") == 1,
              try db.integer("PRAGMA synchronous") == 2,
              try db.string("PRAGMA journal_mode = WAL") == "wal" else { throw Failure.schema }

        switch try db.integer("PRAGMA user_version") {
        case 0:
            try db.transaction {
                try db.execute(Self.schema)
                try validateSchema(db)
            }
        case 1: break
        default: throw Failure.schema
        }
        return try operation(db)
    }

    private func validateSchema(_ db: Connection) throws {
        guard try db.integer("PRAGMA foreign_key_check") == nil,
              try db.string("PRAGMA quick_check(1)") == "ok",
              try db.integer("SELECT count(*) FROM sqlite_schema WHERE type='table' AND name IN ('sessions','events','segments','supersessions','questions','question_parts','selections','published_cleanup')") == 8 else {
            throw Failure.schema
        }
    }

    private enum Binding {
        case text(String), int(Int64), data(Data), null
    }

    private final class Connection {
        let handle: OpaquePointer

        init(path: String) throws {
            var db: OpaquePointer?
            let status = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
            guard status == SQLITE_OK, let db else {
                sqlite3_close(db)
                throw Failure.unavailable
            }
            handle = db
        }

        deinit { sqlite3_close(handle) }

        func transaction(_ body: () throws -> Void) throws {
            try execute("BEGIN IMMEDIATE")
            do {
                try body()
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        func execute(_ sql: String, _ arguments: [Binding] = []) throws {
            if arguments.isEmpty {
                guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
            } else {
                try statement(sql, arguments) { stmt in
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.unavailable }
                }
            }
        }

        func integer(_ sql: String, _ arguments: [Binding] = []) throws -> Int64? {
            try first(sql, arguments) { sqlite3_column_int64($0, 0) }
        }

        func string(_ sql: String) throws -> String? {
            try first(sql, []) { sqlite3_column_text($0, 0).map { String(cString: $0) } ?? "" }
        }

        private func first<Value>(
            _ sql: String, _ arguments: [Binding], _ read: (OpaquePointer) -> Value
        ) throws -> Value? {
            try statement(sql, arguments) { stmt in
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: return read(stmt)
                case SQLITE_DONE: return nil
                default: throw Failure.unavailable
                }
            }
        }

        func decodedSessions(_ sql: String, _ arguments: [Binding]) throws -> [HistorySession] {
            try statement(sql, arguments) { stmt in
                let decoder = JSONDecoder()
                var output: [HistorySession] = []
                while true {
                    switch sqlite3_step(stmt) {
                    case SQLITE_ROW:
                        guard let bytes = sqlite3_column_blob(stmt, 0) else { throw Failure.schema }
                        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                        var session = try decoder.decode(HistorySession.self, from: data)
                        let lastCommitMs = sqlite3_column_int64(stmt, 1)
                        session.lastCommitAt = Date(timeIntervalSince1970: Double(lastCommitMs) / 1_000)
                        output.append(session)
                    case SQLITE_DONE: return output
                    default: throw Failure.unavailable
                    }
                }
            }
        }

        func decoded<Value: Decodable>(_ sql: String, _ arguments: [Binding]) throws -> [Value] {
            try statement(sql, arguments) { stmt in
                let decoder = JSONDecoder()
                var output: [Value] = []
                while true {
                    switch sqlite3_step(stmt) {
                    case SQLITE_ROW:
                        guard let bytes = sqlite3_column_blob(stmt, 0) else { throw Failure.schema }
                        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                        output.append(try decoder.decode(Value.self, from: data))
                    case SQLITE_DONE: return output
                    default: throw Failure.unavailable
                    }
                }
            }
        }

        private func statement<Value>(
            _ sql: String, _ arguments: [Binding], _ body: (OpaquePointer) throws -> Value
        ) throws -> Value {
            var pointer: OpaquePointer?
            defer { sqlite3_finalize(pointer) }
            guard sqlite3_prepare_v2(handle, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else {
                throw Failure.schema
            }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, argument) in arguments.enumerated() {
                let parameter = Int32(index + 1)
                let status: Int32
                switch argument {
                case .text(let text):
                    guard let count = Int32(exactly: text.utf8.count) else { throw Failure.unavailable }
                    status = text.withCString { sqlite3_bind_text(pointer, parameter, $0, count, transient) }
                case .int(let number): status = sqlite3_bind_int64(pointer, parameter, number)
                case .null: status = sqlite3_bind_null(pointer, parameter)
                case .data(let data):
                    guard let count = Int32(exactly: data.count) else { throw Failure.unavailable }
                    status = data.withUnsafeBytes { sqlite3_bind_blob(pointer, parameter, $0.baseAddress, count, transient) }
                }
                guard status == SQLITE_OK else { throw Failure.unavailable }
            }
            return try body(pointer)
        }
    }
}
