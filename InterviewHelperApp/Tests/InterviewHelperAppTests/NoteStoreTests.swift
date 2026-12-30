import Foundation
import NoteCore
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

    private func writeFixture(named name: String, content: String) throws -> URL {
        let url = tempDirectory.appendingPathComponent(name)
        try content.data(using: .utf8)?.write(to: url)
        return url
    }
}
