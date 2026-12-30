import Foundation
import NoteCore
import SQLite3

actor SQLiteNoteStore: NoteStore {
    typealias PermissionSetter = @Sendable (URL, Int16) throws -> Void

    private static let schemaVersion: Int32 = 2
    private static let databaseFileName = "notes.sqlite3"
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let directoryMode: Int16 = 0o700
    private static let fileMode: Int16 = 0o600
    private static let sidecarSuffixes = ["", "-journal", "-wal", "-shm"]

    private struct StoredNoteRow {
        let ordinal: Int
        let noteID: String
        let title: String
        let body: String
    }

    private struct StoredMeta {
        let revision: UInt64
        let emptyTitleCount: Int
        let noteCount: Int
        let diagnosticCount: Int
    }

    private let directoryURL: URL
    private let databaseURL: URL
    private let permissionSetter: PermissionSetter
    private var db: OpaquePointer?
    private var cachedSnapshot: NoteSnapshot?

    init(
        directory: URL? = nil,
        permissionSetter: PermissionSetter? = nil
    ) {
        let resolvedDirectory = directory ?? Self.defaultDirectoryURL()
        self.directoryURL = resolvedDirectory
        self.databaseURL = resolvedDirectory.appendingPathComponent(Self.databaseFileName, isDirectory: false)
        self.permissionSetter = permissionSetter ?? Self.defaultSetPermissions
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    func current() throws -> NoteSnapshot {
        try ensureLoaded()
        return cachedSnapshot ?? NoteSnapshot(revision: 0, notes: [], diagnostics: [])
    }

    func importFile(_ url: URL) throws -> NoteSnapshot {
        guard MarkdownFileAdmission.isAllowedMarkdownURL(url) else {
            throw NoteStoreError.unreadable
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw NoteStoreError.unreadable
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw NoteStoreError.unreadable
        }

        guard let markdown = String(data: data, encoding: .utf8) else {
            throw NoteStoreError.invalidUTF8
        }

        let parsed = MarkdownNoteParser.parse(markdown)
        let storedDiagnostics = parsed.diagnostics.map(StoredDiagnostic.init)

        guard !parsed.notes.isEmpty else {
            throw NoteStoreError.rejected(storedDiagnostics)
        }

        try ensureLoaded()
        let previousSnapshot = cachedSnapshot ?? NoteSnapshot(revision: 0, notes: [], diagnostics: [])
        let (nextRevision, overflow) = previousSnapshot.revision.addingReportingOverflow(1)
        guard !overflow else {
            throw NoteStoreError.write
        }

        let noteRows = try Self.makeStoredNoteRows(from: parsed.notes)
        let emptyTitleCount = storedDiagnostics.reduce(0) { count, diag in
            count + (diag.code == .emptyTitle ? 1 : 0)
        }

        guard let db else {
            throw NoteStoreError.open
        }

        // Verify restrictive permissions before writing any private note content.
        try enforceRestrictivePermissions()

        try replaceDatasetTransaction(
            in: db,
            revision: nextRevision,
            emptyTitleCount: emptyTitleCount,
            notes: noteRows,
            diagnostics: storedDiagnostics
        )

        let newSnapshot = NoteSnapshot(
            revision: nextRevision,
            notes: parsed.notes,
            diagnostics: storedDiagnostics
        )
        cachedSnapshot = newSnapshot
        return newSnapshot
    }

    // MARK: - Lifecycle and Loading

    private static func defaultDirectoryURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let folderName = Bundle.main.bundleIdentifier ?? "InterviewNoteHelper"
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    private static func defaultSetPermissions(_ url: URL, mode: Int16) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode)],
            ofItemAtPath: url.path
        )
    }

    private func enforceRestrictivePermissions() throws {
        let fm = FileManager.default
        do {
            try permissionSetter(directoryURL, Self.directoryMode)
            let dirAttrs = try fm.attributesOfItem(atPath: directoryURL.path)
            guard let dirPerms = dirAttrs[.posixPermissions] as? NSNumber,
                  (dirPerms.intValue & 0o777) == Int(Self.directoryMode) else {
                throw NoteStoreError.open
            }

            for suffix in Self.sidecarSuffixes {
                let filePath = databaseURL.path + suffix
                guard fm.fileExists(atPath: filePath) else {
                    continue
                }
                let fileURL = URL(fileURLWithPath: filePath)
                try permissionSetter(fileURL, Self.fileMode)
                let fileAttrs = try fm.attributesOfItem(atPath: filePath)
                guard let filePerms = fileAttrs[.posixPermissions] as? NSNumber,
                      (filePerms.intValue & 0o777) == Int(Self.fileMode) else {
                    throw NoteStoreError.open
                }
            }
        } catch let error as NoteStoreError {
            throw error
        } catch {
            throw NoteStoreError.open
        }
    }

    private func ensureLoaded() throws {
        if cachedSnapshot != nil {
            return
        }
        let handle = try openDatabaseIfNeeded()
        let snapshot = try loadSnapshot(from: handle)
        cachedSnapshot = snapshot
    }

    private func openDatabaseIfNeeded() throws -> OpaquePointer {
        if let db {
            return db
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } catch {
            throw NoteStoreError.open
        }

        try enforceRestrictivePermissions()

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openResult = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard openResult == SQLITE_OK, let openedDB = handle else {
            if let handle {
                sqlite3_close(handle)
            }
            if openResult == SQLITE_CORRUPT || openResult == SQLITE_NOTADB {
                throw NoteStoreError.corrupt
            }
            throw NoteStoreError.open
        }

        sqlite3_busy_timeout(openedDB, 2_000)

        do {
            try enforceRestrictivePermissions()
            try configureAndValidateSchema(on: openedDB)
            try enforceRestrictivePermissions()
        } catch {
            sqlite3_close(openedDB)
            throw error
        }

        self.db = openedDB
        return openedDB
    }

    private func configureAndValidateSchema(on db: OpaquePointer) throws {
        let existingVersion = try queryUserVersion(on: db)
        if existingVersion == 0 {
            let existingTables = try countUserTables(on: db)
            if existingTables > 0 {
                throw NoteStoreError.incompatibleSchema
            }
            try initializeSchema(on: db)
        } else if existingVersion != Self.schemaVersion {
            throw NoteStoreError.incompatibleSchema
        } else {
            let hasRequired = try hasRequiredTables(on: db)
            guard hasRequired else {
                throw NoteStoreError.corrupt
            }
        }
    }

    private func initializeSchema(on db: OpaquePointer) throws {
        let sql = """
        BEGIN IMMEDIATE TRANSACTION;
        CREATE TABLE meta (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            revision INTEGER NOT NULL CHECK (revision >= 0),
            empty_title_count INTEGER NOT NULL CHECK (empty_title_count >= 0),
            note_count INTEGER NOT NULL CHECK (note_count >= 0),
            diagnostic_count INTEGER NOT NULL CHECK (diagnostic_count >= 0)
        );
        CREATE TABLE notes (
            ordinal INTEGER PRIMARY KEY CHECK (ordinal >= 1),
            note_id TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL,
            body TEXT NOT NULL
        );
        CREATE TABLE diagnostics (
            position INTEGER PRIMARY KEY CHECK (position >= 0),
            severity TEXT NOT NULL,
            code TEXT NOT NULL,
            line INTEGER NOT NULL CHECK (line >= 1),
            section_line INTEGER,
            message TEXT NOT NULL
        );
        INSERT INTO meta (id, revision, empty_title_count, note_count, diagnostic_count) VALUES (1, 0, 0, 0, 0);
        PRAGMA user_version = \(Self.schemaVersion);
        COMMIT;
        """
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        if rc != SQLITE_OK {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB ? NoteStoreError.corrupt : NoteStoreError.open
        }
    }

    // MARK: - Queries

    private func queryUserVersion(on db: OpaquePointer) throws -> Int32 {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil)
        guard rc == SQLITE_OK, let statement = stmt else {
            throw rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB ? NoteStoreError.corrupt : NoteStoreError.open
        }
        defer { sqlite3_finalize(statement) }

        let stepRC = sqlite3_step(statement)
        guard stepRC == SQLITE_ROW else {
            throw stepRC == SQLITE_CORRUPT || stepRC == SQLITE_NOTADB ? NoteStoreError.corrupt : NoteStoreError.open
        }
        return sqlite3_column_int(statement, 0)
    }

    private func countUserTables(on db: OpaquePointer) throws -> Int {
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%';"
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.corrupt
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NoteStoreError.corrupt
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func hasRequiredTables(on db: OpaquePointer) throws -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('meta', 'notes', 'diagnostics');"
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.corrupt
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NoteStoreError.corrupt
        }
        return sqlite3_column_int64(statement, 0) == 3
    }

    private func loadSnapshot(from db: OpaquePointer) throws -> NoteSnapshot {
        let meta = try loadMeta(from: db)
        let rows = try loadNoteRows(from: db)
        let diagnostics = try loadDiagnostics(from: db)

        guard rows.count == meta.noteCount,
              diagnostics.count == meta.diagnosticCount else {
            throw NoteStoreError.corrupt
        }

        if meta.revision == 0 {
            guard meta.emptyTitleCount == 0,
                  meta.noteCount == 0,
                  meta.diagnosticCount == 0,
                  rows.isEmpty,
                  diagnostics.isEmpty else {
                throw NoteStoreError.corrupt
            }
            return NoteSnapshot(revision: 0, notes: [], diagnostics: [])
        }

        guard !rows.isEmpty else {
            throw NoteStoreError.corrupt
        }

        let persistedEmptyTitleCount = diagnostics.reduce(0) { count, diag in
            count + (diag.code == .emptyTitle ? 1 : 0)
        }
        guard persistedEmptyTitleCount == meta.emptyTitleCount else {
            throw NoteStoreError.corrupt
        }

        let notes = try Self.rehydrateNotes(from: rows, emptyTitleLimit: meta.emptyTitleCount)
        return NoteSnapshot(revision: meta.revision, notes: notes, diagnostics: diagnostics)
    }

    private func loadMeta(from db: OpaquePointer) throws -> StoredMeta {
        var stmt: OpaquePointer?
        let sql = "SELECT revision, empty_title_count, note_count, diagnostic_count FROM meta WHERE id = 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.corrupt
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NoteStoreError.corrupt
        }
        let rawRevision = sqlite3_column_int64(statement, 0)
        let rawEmptyTitles = sqlite3_column_int64(statement, 1)
        let rawNoteCount = sqlite3_column_int64(statement, 2)
        let rawDiagnosticCount = sqlite3_column_int64(statement, 3)
        guard rawRevision >= 0,
              rawEmptyTitles >= 0,
              rawNoteCount >= 0,
              rawDiagnosticCount >= 0,
              let emptyTitleCount = Int(exactly: rawEmptyTitles),
              let noteCount = Int(exactly: rawNoteCount),
              let diagnosticCount = Int(exactly: rawDiagnosticCount) else {
            throw NoteStoreError.corrupt
        }
        return StoredMeta(
            revision: UInt64(rawRevision),
            emptyTitleCount: emptyTitleCount,
            noteCount: noteCount,
            diagnosticCount: diagnosticCount
        )
    }

    private func loadNoteRows(from db: OpaquePointer) throws -> [StoredNoteRow] {
        var stmt: OpaquePointer?
        let sql = "SELECT ordinal, note_id, title, body FROM notes ORDER BY ordinal ASC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.corrupt
        }
        defer { sqlite3_finalize(statement) }

        var rows: [StoredNoteRow] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE {
                break
            }
            guard rc == SQLITE_ROW else {
                throw NoteStoreError.corrupt
            }
            let rawOrdinal = sqlite3_column_int64(statement, 0)
            guard rawOrdinal >= 1,
                  let ordinal = Int(exactly: rawOrdinal),
                  let noteID = readText(statement, column: 1),
                  let title = readText(statement, column: 2),
                  let body = readText(statement, column: 3) else {
                throw NoteStoreError.corrupt
            }
            rows.append(StoredNoteRow(ordinal: ordinal, noteID: noteID, title: title, body: body))
        }
        return rows
    }

    private func loadDiagnostics(from db: OpaquePointer) throws -> [StoredDiagnostic] {
        var stmt: OpaquePointer?
        let sql = "SELECT position, severity, code, line, section_line, message FROM diagnostics ORDER BY position ASC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.corrupt
        }
        defer { sqlite3_finalize(statement) }

        var diagnostics: [StoredDiagnostic] = []
        var expectedPosition: Int64 = 0
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE {
                break
            }
            guard rc == SQLITE_ROW else {
                throw NoteStoreError.corrupt
            }
            let position = sqlite3_column_int64(statement, 0)
            guard position == expectedPosition else {
                throw NoteStoreError.corrupt
            }
            expectedPosition += 1
            guard let severityRaw = readText(statement, column: 1),
                  let severity = ImportDiagnostic.Severity(rawValue: severityRaw),
                  let codeRaw = readText(statement, column: 2),
                  let code = ImportDiagnostic.Code(rawValue: codeRaw),
                  let message = readText(statement, column: 5) else {
                throw NoteStoreError.corrupt
            }
            let rawLine = sqlite3_column_int64(statement, 3)
            guard rawLine >= 1, let line = Int(exactly: rawLine) else {
                throw NoteStoreError.corrupt
            }
            let sectionLine: Int?
            if sqlite3_column_type(statement, 4) == SQLITE_NULL {
                sectionLine = nil
            } else {
                let rawSectionLine = sqlite3_column_int64(statement, 4)
                guard rawSectionLine >= 1, let parsedSectionLine = Int(exactly: rawSectionLine) else {
                    throw NoteStoreError.corrupt
                }
                sectionLine = parsedSectionLine
            }
            diagnostics.append(
                StoredDiagnostic(
                    severity: severity,
                    code: code,
                    line: line,
                    sectionLine: sectionLine,
                    message: message
                )
            )
        }
        return diagnostics
    }

    // MARK: - Transactional Replacement

    private func replaceDatasetTransaction(
        in db: OpaquePointer,
        revision: UInt64,
        emptyTitleCount: Int,
        notes: [StoredNoteRow],
        diagnostics: [StoredDiagnostic]
    ) throws {
        guard revision <= UInt64(Int64.max) else {
            throw NoteStoreError.write
        }

        let beginRC = sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
        guard beginRC == SQLITE_OK else {
            throw NoteStoreError.write
        }

        do {
            try exec("DELETE FROM diagnostics;", on: db)
            try exec("DELETE FROM notes;", on: db)
            try exec("DELETE FROM meta;", on: db)

            try insertMeta(
                revision: Int64(revision),
                emptyTitleCount: Int64(emptyTitleCount),
                noteCount: Int64(notes.count),
                diagnosticCount: Int64(diagnostics.count),
                on: db
            )
            try insertNotes(notes, on: db)
            try insertDiagnostics(diagnostics, on: db)

            // Complete all fallible permission checks before committing so a failure rolls back cleanly.
            try enforceRestrictivePermissions()

            try exec("COMMIT;", on: db)
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw NoteStoreError.write
        }
    }

    private func exec(_ sql: String, on db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NoteStoreError.write
        }
    }

    private func insertMeta(
        revision: Int64,
        emptyTitleCount: Int64,
        noteCount: Int64,
        diagnosticCount: Int64,
        on db: OpaquePointer
    ) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO meta (id, revision, empty_title_count, note_count, diagnostic_count) VALUES (1, ?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.write
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_bind_int64(statement, 1, revision) == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, emptyTitleCount) == SQLITE_OK,
              sqlite3_bind_int64(statement, 3, noteCount) == SQLITE_OK,
              sqlite3_bind_int64(statement, 4, diagnosticCount) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else {
            throw NoteStoreError.write
        }
    }

    private func insertNotes(_ notes: [StoredNoteRow], on db: OpaquePointer) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO notes (ordinal, note_id, title, body) VALUES (?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.write
        }
        defer { sqlite3_finalize(statement) }

        for row in notes {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)

            guard sqlite3_bind_int64(statement, 1, Int64(row.ordinal)) == SQLITE_OK else {
                throw NoteStoreError.write
            }
            try bindText(statement, index: 2, value: row.noteID)
            try bindText(statement, index: 3, value: row.title)
            try bindText(statement, index: 4, value: row.body)

            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw NoteStoreError.write
            }
        }
    }

    private func insertDiagnostics(_ diagnostics: [StoredDiagnostic], on db: OpaquePointer) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO diagnostics (position, severity, code, line, section_line, message) VALUES (?, ?, ?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
            throw NoteStoreError.write
        }
        defer { sqlite3_finalize(statement) }

        for (index, diag) in diagnostics.enumerated() {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)

            guard sqlite3_bind_int64(statement, 1, Int64(index)) == SQLITE_OK else {
                throw NoteStoreError.write
            }
            try bindText(statement, index: 2, value: diag.severity.rawValue)
            try bindText(statement, index: 3, value: diag.code.rawValue)
            guard sqlite3_bind_int64(statement, 4, Int64(diag.line)) == SQLITE_OK else {
                throw NoteStoreError.write
            }
            if let sectionLine = diag.sectionLine {
                guard sqlite3_bind_int64(statement, 5, Int64(sectionLine)) == SQLITE_OK else {
                    throw NoteStoreError.write
                }
            } else {
                guard sqlite3_bind_null(statement, 5) == SQLITE_OK else {
                    throw NoteStoreError.write
                }
            }
            try bindText(statement, index: 6, value: diag.message)

            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw NoteStoreError.write
            }
        }
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) throws {
        let bytes = Array(value.utf8)
        let rc: Int32
        if bytes.isEmpty {
            rc = sqlite3_bind_text(stmt, index, "", 0, Self.sqliteTransient)
        } else {
            rc = bytes.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                    return SQLITE_ERROR
                }
                return sqlite3_bind_text(stmt, index, base, Int32(bytes.count), Self.sqliteTransient)
            }
        }
        guard rc == SQLITE_OK else {
            throw NoteStoreError.write
        }
    }

    private func readText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, column) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        if byteCount == 0 {
            return ""
        }
        let buffer = UnsafeBufferPointer(start: ptr, count: byteCount)
        return String(bytes: buffer, encoding: .utf8)
    }

    // MARK: - Rehydration and Validation

    private static func makeStoredNoteRows(from notes: [Note]) throws -> [StoredNoteRow] {
        var rows: [StoredNoteRow] = []
        rows.reserveCapacity(notes.count)
        var previousOrdinal = 0
        for note in notes {
            guard let ordinal = parseOrdinal(from: note.id),
                  ordinal > previousOrdinal,
                  note.id.rawValue == formatNoteID(ordinal: ordinal) else {
                throw NoteStoreError.corrupt
            }
            previousOrdinal = ordinal
            rows.append(
                StoredNoteRow(
                    ordinal: ordinal,
                    noteID: note.id.rawValue,
                    title: note.title,
                    body: note.body
                )
            )
        }
        return rows
    }

    private static func rehydrateNotes(from rows: [StoredNoteRow], emptyTitleLimit: Int) throws -> [Note] {
        guard !rows.isEmpty, emptyTitleLimit >= 0 else {
            throw NoteStoreError.corrupt
        }

        var nextOrdinal = 1
        var totalGaps = 0
        var markdown = ""

        for row in rows {
            guard row.ordinal >= nextOrdinal,
                  let validatedID = NoteID(rawValue: row.noteID),
                  validatedID.rawValue == formatNoteID(ordinal: row.ordinal),
                  !row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NoteStoreError.corrupt
            }

            let gap = row.ordinal - nextOrdinal
            let (updatedGaps, overflow) = totalGaps.addingReportingOverflow(gap)
            guard !overflow, updatedGaps <= emptyTitleLimit else {
                throw NoteStoreError.corrupt
            }
            totalGaps = updatedGaps

            for _ in 0..<gap {
                markdown.append("##\n")
            }

            markdown.append("## ")
            markdown.append(row.title)
            markdown.append("\n")
            if !row.body.isEmpty {
                markdown.append(row.body)
                markdown.append("\n")
            }

            nextOrdinal = row.ordinal + 1
        }

        let reparsed = MarkdownNoteParser.parse(markdown)
        guard reparsed.notes.count == rows.count else {
            throw NoteStoreError.corrupt
        }

        for (expected, actual) in zip(rows, reparsed.notes) {
            guard actual.id.rawValue == expected.noteID,
                  actual.title == expected.title,
                  actual.body == expected.body else {
                throw NoteStoreError.corrupt
            }
        }

        return reparsed.notes
    }

    private static func parseOrdinal(from noteID: NoteID) -> Int? {
        guard noteID.rawValue.hasPrefix("n") else {
            return nil
        }
        guard let ordinal = Int(noteID.rawValue.dropFirst()), ordinal >= 1 else {
            return nil
        }
        return ordinal
    }

    private static func formatNoteID(ordinal: Int) -> String {
        if ordinal < 10 {
            return "n00\(ordinal)"
        } else if ordinal < 100 {
            return "n0\(ordinal)"
        } else {
            return "n\(ordinal)"
        }
    }
}
