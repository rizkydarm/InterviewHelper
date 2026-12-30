import Foundation
import XCTest
import NoteCore
@testable import InterviewHelperApp

final class QAAdversarialTests: XCTestCase {
    // MARK: - Packaging / Settings Validation

    @MainActor
    func testDefaultsSettingsStoreClearsInvalidCLIPathAndDefaultsSafely() {
        let suiteName = "com.interviewnotehelper.qa.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("relative/agy", forKey: DefaultsSettingsStore.cliPathKey)
        defaults.set("invalid-size", forKey: DefaultsSettingsStore.textSizeKey)

        let store = DefaultsSettingsStore(defaults: defaults)
        let loaded = store.load()
        XCTAssertTrue(loaded.isTranscriptVisible)
        XCTAssertEqual(loaded.textSize, .small)
        XCTAssertNil(loaded.cliPath)
        XCTAssertNil(defaults.object(forKey: DefaultsSettingsStore.cliPathKey))
    }

    func testExecutableDiscoveryRejectsRelativePathsAndUsesAbsoluteFallback() {
        let discovery = ACPExecutableDiscovery(
            environment: ["PATH": "relative/bin:/custom/bin"],
            knownPaths: ["/opt/homebrew/bin/agy"],
            isExecutableFile: { path in path == "/custom/bin/agy" }
        )

        XCTAssertEqual(discovery.resolve(preferredPath: "agy"), "/custom/bin/agy")
        XCTAssertNil(
            ACPExecutableDiscovery(
                environment: ["PATH": ""],
                knownPaths: ["/opt/homebrew/bin/agy"],
                isExecutableFile: { _ in false }
            ).resolve(preferredPath: "/nonexistent/agy")
        )
    }

    // MARK: - OverlayState & Candidate Handling

    func testOverlayContentRejectsOutOfBoundsCandidateSlotsAndEmptyFullAnswer() throws {
        let note = try XCTUnwrap(OverlayFixture.sampleNotes.first)
        let display = OverlayFixture.sampleDisplay(
            for: note,
            transcript: "test",
            source: .local,
            candidates: [Candidate(id: note.id, title: note.title)]
        )
        let content = OverlayContent.selected(display, fullAnswer: "   \n ", expanded: true)
        XCTAssertFalse(content.hasFullAnswer)
        XCTAssertFalse(content.isAnswerExpanded)
        XCTAssertEqual(content.togglingAnswer(), .selected(display, fullAnswer: nil, expanded: false))
        XCTAssertEqual(content.candidateID(at: 1), note.id)
        XCTAssertNil(content.candidateID(at: 2))
        XCTAssertNil(content.candidateID(at: 0))
        XCTAssertNil(content.candidateID(at: 4))
    }

    // MARK: - Live DisplayProjection Revision Safety

    func testDisplayProjectionRejectsCrossRevisionSelection() {
        let notes = MarkdownNoteParser.parse("## Alpha\nQ: Q1?\n- p1\n---\nA1\n").notes
        let snapshotV2 = NoteSnapshot(revision: 2, notes: notes, diagnostics: [])
        let staleSelection = LiveSelectionState(
            revision: 1,
            selectedID: notes[0].id,
            candidateIDs: [notes[0].id],
            source: .agy,
            expanded: true,
            isManualAuthoritative: false
        )

        let projected = DisplayProjection.projectContent(
            selection: staleSelection,
            transcript: "hello",
            isTranscriptVisible: true,
            noHit: false,
            snapshot: snapshotV2
        )
        XCTAssertEqual(projected, .empty(transcript: "hello", noHit: false))
    }

    func testDisplayProjectionHidesTranscriptWhenDisabled() {
        let notes = MarkdownNoteParser.parse("## Alpha\nQ: Q1?\n- p1\n---\nA1\n").notes
        let snapshot = NoteSnapshot(revision: 1, notes: notes, diagnostics: [])
        let selection = LiveSelectionState(
            revision: 1,
            selectedID: notes[0].id,
            candidateIDs: [notes[0].id],
            source: .agy,
            expanded: false,
            isManualAuthoritative: false
        )

        let projected = DisplayProjection.projectContent(
            selection: selection,
            transcript: "sensitive-transcript-line",
            isTranscriptVisible: false,
            noHit: false,
            snapshot: snapshot
        )
        XCTAssertNil(projected.transcript)
    }

    // MARK: - ACPClient Stale Generation & Unavailable State

    func testACPClientStaleStartReturnsFinishedStream() async {
        let client = ACPClient()
        let first = await client.start(generation: 5, cliPath: "/nonexistent/agy")
        _ = first

        let stale = await client.start(generation: 4, cliPath: "/nonexistent/agy")
        var events: [ACPStatus] = []
        for await status in stale {
            events.append(status)
        }
        XCTAssertTrue(events.isEmpty, "Stale start command must return an already-finished stream.")
        await client.stop(generation: 6)
    }

    func testACPClientRejectsBlankTranscriptBeforeIO() async {
        let client = ACPClient()
        let notes = MarkdownNoteParser.parse("## Alpha\nQ: Q1?\n").notes
        let badRequest = MatchRequest(transcript: "   ", questions: notes.compactMap(\.questionEntry))
        do {
            _ = try await client.match(badRequest)
            XCTFail("Expected protocolFailure for blank transcript")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - SQLiteNoteStore Revision Atomicity & Rejection

    func testSQLiteNoteStoreFailedImportPreservesPreviousRevision() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-qa-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SQLiteNoteStore(directory: tempDir)
        let validURL = tempDir.appendingPathComponent("valid.md")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try "## Alpha\nQ: Q1?\nKeywords: k1\n- s1\n---\nFull answer\n".write(to: validURL, atomically: true, encoding: .utf8)

        let first = try await store.importFile(validURL)
        XCTAssertEqual(first.revision, 1)
        XCTAssertEqual(first.notes.count, 1)

        let invalidURL = tempDir.appendingPathComponent("invalid.md")
        try "No headings here at all".write(to: invalidURL, atomically: true, encoding: .utf8)

        do {
            _ = try await store.importFile(invalidURL)
            XCTFail("Expected rejected error for headingless file")
        } catch NoteStoreError.rejected(let diags) {
            XCTAssertFalse(diags.isEmpty)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let afterFailure = try await store.current()
        XCTAssertEqual(afterFailure.revision, 1)
        XCTAssertEqual(afterFailure.notes.count, 1)
        XCTAssertEqual(afterFailure.notes[0].title, "Alpha")
    }
}
