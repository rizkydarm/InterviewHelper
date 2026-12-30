import Foundation
import NoteCore
import SQLite3
import XCTest
@testable import InterviewHelperApp

final class NoteStoreTests: XCTestCase {
    private var tempDirectory: URL!
    private var defaultsSuiteName: String!
    private var userDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("InterviewNoteHelperTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tempDirectory = root

        defaultsSuiteName = "com.rizkydarm.InterviewNoteHelper.tests.\(UUID().uuidString)"
        userDefaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
    }

    override func tearDownWithError() throws {
        if let defaultsSuiteName {
            userDefaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        userDefaults = nil
        defaultsSuiteName = nil

        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try super.tearDownWithError()
    }

    func testInitialCurrentReturnsRevisionZero() async throws {
        let store = SQLiteNoteStore(directory: tempDirectory.appendingPathComponent("store", isDirectory: true))
        let snapshot = try await store.current()
        XCTAssertEqual(snapshot.revision, 0)
        XCTAssertTrue(snapshot.notes.isEmpty)
        XCTAssertTrue(snapshot.diagnostics.isEmpty)
    }

    func testRoundTripImportStoreAndReloadPreservesIDsOrderAndDiagnostics() async throws {
        let markdown = """
        Preamble line ignored
        ##   
        Q: skipped section

        ## 月面図書館の工夫
        Q: 月面図書館ではどんな工夫をしましたか？
        Keywords: 返却箱, 色分け
        - 無重力でも本が飛び出さないように…
        - 返却先が一目で分かるように…
        ---
        返却箱に柔らかいふたを付けました。

        ## 軌道植物園の自動化
        Keywords: 水分センサー
        - 乾燥に早く気づける仕組みを…
        ---
        鉢ごとに水分センサーを配置しました。

        ## 砂漠天文台の記録
        Q: 記録はどう残しましたか？
        Keywords: 点検表
        - 毎朝確認して…
        ---
        点検表を共有しました。
        ---
        Q: ここは本文です
        """
        let mdURL = try writeFixture(named: "fictional.md", content: markdown)
        let storeDir = tempDirectory.appendingPathComponent("store", isDirectory: true)

        let writer = SQLiteNoteStore(directory: storeDir)
        let imported = try await writer.importFile(mdURL)

        XCTAssertEqual(imported.revision, 1)
        XCTAssertEqual(imported.notes.map(\.id.rawValue), ["n002", "n003", "n004"])
        XCTAssertTrue(imported.diagnostics.contains { $0.code == .preamble && $0.severity == .warning })
        XCTAssertTrue(imported.diagnostics.contains { $0.code == .emptyTitle && $0.severity == .error })
        XCTAssertTrue(imported.diagnostics.contains { $0.code == .missingQuestion && $0.severity == .warning })

        let reader = SQLiteNoteStore(directory: storeDir)
        let reloaded = try await reader.current()

        XCTAssertEqual(reloaded.revision, imported.revision)
        XCTAssertEqual(reloaded.notes, imported.notes)
        XCTAssertEqual(reloaded.diagnostics, imported.diagnostics)

        // Missing-Q note (n003) is locally searchable by title and excluded from ACP projection.
        let missingQNote = try XCTUnwrap(reloaded.notes.first(where: { $0.id.rawValue == "n003" }))
        XCTAssertNil(missingQNote.questionEntry)
        let localHits = KeywordMatcher.rank("軌道植物園", in: reloaded.notes, limit: 3)
        XCTAssertEqual(localHits.first?.id, missingQNote.id)
        XCTAssertEqual(reloaded.notes.compactMap(\.questionEntry).map(\.id.rawValue), ["n002", "n004"])

        // Verify restrictive POSIX permissions on directory and SQLite file.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: storeDir.path)
        let dirPerms = try XCTUnwrap(dirAttrs[.posixPermissions] as? NSNumber)
        XCTAssertEqual(dirPerms.intValue & 0o777, 0o700)

        let dbPath = storeDir.appendingPathComponent("notes.sqlite3").path
        let dbAttrs = try FileManager.default.attributesOfItem(atPath: dbPath)
        let dbPerms = try XCTUnwrap(dbAttrs[.posixPermissions] as? NSNumber)
        XCTAssertEqual(dbPerms.intValue & 0o777, 0o600)
    }

    func testFailedReplacementPreservesPreviousDataset() async throws {
        let validMD = """
        ## 最初のノート
        Q: テスト質問は？
        Keywords: 確認
        - まず確認して…
        ---
        確認しました。
        """
        let validURL = try writeFixture(named: "valid.md", content: validMD)
        let storeDir = tempDirectory.appendingPathComponent("store", isDirectory: true)
        let store = SQLiteNoteStore(directory: storeDir)

        let initial = try await store.importFile(validURL)
        XCTAssertEqual(initial.revision, 1)
        XCTAssertEqual(initial.notes.map(\.id.rawValue), ["n001"])

        // Unreadable missing file.
        let missingURL = tempDirectory.appendingPathComponent("does-not-exist.md")
        do {
            _ = try await store.importFile(missingURL)
            XCTFail("Expected NoteStoreError.unreadable")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .unreadable)
        }

        // Invalid UTF-8 bytes.
        let badUTF8URL = tempDirectory.appendingPathComponent("bad-utf8.md")
        try Data([0xFF, 0xFE, 0x80]).write(to: badUTF8URL)
        do {
            _ = try await store.importFile(badUTF8URL)
            XCTFail("Expected NoteStoreError.invalidUTF8")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .invalidUTF8)
        }

        // Rejected Markdown with no usable sections.
        let emptyURL = try writeFixture(named: "empty.md", content: "No headings here\n")
        do {
            _ = try await store.importFile(emptyURL)
            XCTFail("Expected NoteStoreError.rejected")
        } catch let error as NoteStoreError {
            if case .rejected(let diagnostics) = error {
                XCTAssertTrue(diagnostics.contains { $0.code == .noNotes && $0.severity == .error })
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // Previous snapshot preserved in memory and after reopen.
        let afterFailures = try await store.current()
        XCTAssertEqual(afterFailures, initial)

        let reopened = SQLiteNoteStore(directory: storeDir)
        let reloaded = try await reopened.current()
        XCTAssertEqual(reloaded, initial)
    }

    func testIdenticalReimportIncrementsRevision() async throws {
        let md = """
        ## 同じノート
        Q: 同じ質問？
        Keywords: 同じ
        - 同じ内容…
        ---
        同じ回答です。
        """
        let url = try writeFixture(named: "same.md", content: md)
        let store = SQLiteNoteStore(directory: tempDirectory.appendingPathComponent("store", isDirectory: true))

        let first = try await store.importFile(url)
        let second = try await store.importFile(url)

        XCTAssertEqual(first.revision, 1)
        XCTAssertEqual(second.revision, 2)
        XCTAssertEqual(first.notes, second.notes)
        XCTAssertEqual(first.diagnostics, second.diagnostics)
    }

    @MainActor
    func testSettingsStoreDefaultsPersistenceAndValidation() {
        let store = DefaultsSettingsStore(defaults: userDefaults)

        // Safe defaults on empty suite.
        let defaultsLoaded = store.load()
        XCTAssertEqual(
            defaultsLoaded,
            AppSettings(isTranscriptVisible: true, textSize: .small, cliPath: nil)
        )

        // Save valid values and reload from a fresh instance.
        let expected = AppSettings(
            isTranscriptVisible: false,
            textSize: .large,
            cliPath: "/opt/homebrew/bin/agy"
        )
        store.save(expected)

        let reloadedStore = DefaultsSettingsStore(defaults: userDefaults)
        XCTAssertEqual(reloadedStore.load(), expected)

        // Invalid relative CLI path is cleared on load.
        userDefaults.set("relative/agy", forKey: DefaultsSettingsStore.cliPathKey)
        userDefaults.set("not-a-valid-size", forKey: DefaultsSettingsStore.textSizeKey)
        let sanitized = reloadedStore.load()
        XCTAssertNil(sanitized.cliPath)
        XCTAssertNil(userDefaults.object(forKey: DefaultsSettingsStore.cliPathKey))
        XCTAssertEqual(sanitized.textSize, .small)
    }

    func testDisclosureTextStatesDataBoundary() {
        let text = ImportDisclosure.message.lowercased()
        XCTAssertTrue(text.contains("transcript"))
        XCTAssertTrue(text.contains("q lines"))
        XCTAssertTrue(text.contains("google"))
        XCTAssertTrue(text.contains("agy"))
        XCTAssertTrue(text.contains("local"))
    }

    func testTruncatedNoteSuffixDetectedOnReload() async throws {
        let md = """
        ## 一つ目のノート
        Q: 最初の質問？
        - 要点1…
        ---
        回答1。

        ## 二つ目のノート
        Q: 二番目の質問？
        - 要点2…
        ---
        回答2。
        """
        let url = try writeFixture(named: "two.md", content: md)
        let storeDir = tempDirectory.appendingPathComponent("truncated-notes", isDirectory: true)
        let writer = SQLiteNoteStore(directory: storeDir)
        let imported = try await writer.importFile(url)
        XCTAssertEqual(imported.notes.count, 2)

        try execSQL(
            "DELETE FROM notes WHERE ordinal = 2;",
            at: storeDir.appendingPathComponent("notes.sqlite3")
        )

        let reopened = SQLiteNoteStore(directory: storeDir)
        do {
            _ = try await reopened.current()
            XCTFail("Expected NoteStoreError.corrupt when trailing note is missing")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .corrupt)
        }
    }

    func testTruncatedDiagnosticAndPositionGapDetectedOnReload() async throws {
        let md = """
        Preamble line
        ## ノートA
        Keywords: test
        - 要点…
        ---
        回答。
        """
        let url = try writeFixture(named: "diags.md", content: md)
        let storeDir = tempDirectory.appendingPathComponent("truncated-diags", isDirectory: true)
        let writer = SQLiteNoteStore(directory: storeDir)
        let imported = try await writer.importFile(url)
        XCTAssertGreaterThanOrEqual(imported.diagnostics.count, 2)

        let lastPos = imported.diagnostics.count - 1
        try execSQL(
            "DELETE FROM diagnostics WHERE position = \(lastPos);",
            at: storeDir.appendingPathComponent("notes.sqlite3")
        )

        let reopened = SQLiteNoteStore(directory: storeDir)
        do {
            _ = try await reopened.current()
            XCTFail("Expected NoteStoreError.corrupt when trailing diagnostic is missing")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .corrupt)
        }
    }

    func testImportRejectsNonMarkdownAndRemoteURLPreservingSnapshot() async throws {
        let validURL = try writeFixture(named: "valid.md", content: "## Alpha\nQ: Q?\n- point\n---\nanswer\n")
        let storeDir = tempDirectory.appendingPathComponent("admission", isDirectory: true)
        let store = SQLiteNoteStore(directory: storeDir)
        let initial = try await store.importFile(validURL)

        let txtURL = try writeFixture(named: "plain.txt", content: "## Beta\nQ: Q?\n- point\n---\nanswer\n")
        do {
            _ = try await store.importFile(txtURL)
            XCTFail("Expected .txt import to be rejected")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .unreadable)
        }

        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/notes.md"))
        do {
            _ = try await store.importFile(remoteURL)
            XCTFail("Expected non-file URL import to be rejected")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .unreadable)
        }

        let afterReject = try await store.current()
        XCTAssertEqual(afterReject, initial)
    }

    func testPermissionHardeningTightensPermissivePathsAndSidecars() async throws {
        let storeDir = tempDirectory.appendingPathComponent("perms", isDirectory: true)
        try FileManager.default.createDirectory(
            at: storeDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o755))]
        )
        let walURL = storeDir.appendingPathComponent("notes.sqlite3-wal")
        try Data().write(to: walURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o644))],
            ofItemAtPath: walURL.path
        )

        let store = SQLiteNoteStore(directory: storeDir)
        _ = try await store.current()

        let dirPerms = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: storeDir.path)[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(dirPerms.intValue & 0o777, 0o700)

        let walPerms = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: walURL.path)[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(walPerms.intValue & 0o777, 0o600)
    }

    func testFailedPermissionHardeningFailsClosed() async throws {
        let storeDir = tempDirectory.appendingPathComponent("perms-fail", isDirectory: true)
        let store = SQLiteNoteStore(
            directory: storeDir,
            permissionSetter: { _, _ in
                throw NSError(domain: "TestPermissionError", code: 1)
            }
        )
        do {
            _ = try await store.current()
            XCTFail("Expected NoteStoreError.open when permission hardening fails")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .open)
        }
    }

    func testFailedLastPermissionPassRollsBackLiveAndReopenedSnapshot() async throws {
        final class PermissionFailureGate: @unchecked Sendable {
            private let lock = NSLock()
            private var armNextFailure = false
            private var seenDirectoryAfterArm = false

            func armLastPassFailure() {
                lock.lock()
                armNextFailure = true
                seenDirectoryAfterArm = false
                lock.unlock()
            }

            func check(_ url: URL) throws {
                lock.lock()
                defer { lock.unlock() }
                guard armNextFailure else {
                    return
                }
                // First pass after arming runs before BEGIN; fail on the second
                // directory permission check inside the transaction before COMMIT.
                if url.lastPathComponent != "notes.sqlite3",
                   !url.lastPathComponent.hasPrefix("notes.sqlite3-") {
                    if seenDirectoryAfterArm {
                        throw NSError(domain: "TestPermissionError", code: 2)
                    }
                    seenDirectoryAfterArm = true
                }
            }
        }

        let gate = PermissionFailureGate()
        let storeDir = tempDirectory.appendingPathComponent("perms-rollback", isDirectory: true)
        let store = SQLiteNoteStore(
            directory: storeDir,
            permissionSetter: { url, mode in
                try gate.check(url)
                try FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: mode)],
                    ofItemAtPath: url.path
                )
            }
        )

        let firstURL = try writeFixture(
            named: "first.md",
            content: "## Alpha\nQ: First?\n- point one\n---\nanswer one\n"
        )
        let initial = try await store.importFile(firstURL)
        XCTAssertEqual(initial.revision, 1)
        XCTAssertEqual(initial.notes.map(\.title), ["Alpha"])

        let secondURL = try writeFixture(
            named: "second.md",
            content: "## Beta\nQ: Second?\n- point two\n---\nanswer two\n"
        )
        gate.armLastPassFailure()
        do {
            _ = try await store.importFile(secondURL)
            XCTFail("Expected NoteStoreError.write when final pre-commit permission check fails")
        } catch let error as NoteStoreError {
            XCTAssertEqual(error, .write)
        }

        let liveAfterFailure = try await store.current()
        XCTAssertEqual(liveAfterFailure, initial)

        let reopened = SQLiteNoteStore(directory: storeDir)
        let reloadedAfterFailure = try await reopened.current()
        XCTAssertEqual(reloadedAfterFailure, initial)
    }

    private func execSQL(_ sql: String, at dbURL: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            XCTFail("Failed to open SQLite DB at \(dbURL.path)")
            return
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(handle))
            XCTFail("SQL failed: \(msg)")
            return
        }
    }

    private func writeFixture(named name: String, content: String) throws -> URL {
        let url = tempDirectory.appendingPathComponent(name)
        try content.data(using: .utf8)?.write(to: url)
        return url
    }
}
