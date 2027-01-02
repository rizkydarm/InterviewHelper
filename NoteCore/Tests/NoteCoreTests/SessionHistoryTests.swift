import Foundation
import NoteCore
import XCTest

final class SessionHistoryTests: XCTestCase {
    private func makeStore() -> SessionHistoryStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return SessionHistoryStore(root: root)
    }

    func testReopenPreservesOrderedEventsAndSeparateCleanup() throws {
        let store = makeStore()
        var session = HistorySession(startedAt: Date(timeIntervalSince1970: 10), provider: .tinyASR)
        try store.create(session)
        let segment = HistorySegment(TranscriptSegment(
            text: "How did the fictional lunar library open?",
            range: Duration.milliseconds(250)..<Duration.seconds(3)
        ))
        let note = try XCTUnwrap(MarkdownNoteParser.parse("""
        ## Lunar library
        Q: How did it open?
        - Fictional private answer.
        """).notes.first)
        let match = HistoryMatch(questionNumber: 1, question: segment, method: .local, note: note)
        try store.append(.match(match), sessionID: session.id, sequence: 10)
        try store.append(.segment(segment), sessionID: session.id, sequence: 2)
        let directory = store.root.appendingPathComponent(session.id.uuidString)
        try Data("partial".utf8).write(to: directory.appendingPathComponent(".interrupted-write"))

        let reopened = SessionHistoryStore(root: store.root)
        let interrupted = try reopened.detail(session.id)
        XCTAssertNil(interrupted.session.endedAt)
        XCTAssertEqual(interrupted.events, [.segment(segment), .match(match)])
        XCTAssertEqual(interrupted.segments.first?.start, 0.25)
        XCTAssertNil(interrupted.matches.first?.noteTitle)

        session.selectedProvider = .apple
        session.endedAt = Date(timeIntervalSince1970: 20)
        try store.update(session)
        let cleanup = HistoryCleanup(text: "Edited question.", model: ACPProtocolConstants.requiredModelID)
        try store.saveCleanup(cleanup, sessionID: session.id)
        let detail = try reopened.detail(session.id)
        XCTAssertEqual(detail.session.endedAt, session.endedAt)
        XCTAssertEqual(detail.session.transcriptionMethod, "Apple SpeechAnalyzer")
        XCTAssertEqual(detail.rawTranscript, interrupted.rawTranscript)
        XCTAssertEqual(detail.cleanup, cleanup)
        XCTAssertTrue(detail.plainText(cleaned: true).contains("Machine-formatted transcript"))
        XCTAssertTrue(detail.plainText(includeReferences: true).contains("n001"))
        XCTAssertFalse(detail.plainText().contains("n001"))
        XCTAssertFalse(detail.plainText(includeReferences: true).contains("Fictional private answer"))
    }

    func testOrderingAndDeletionPreventLateWrites() throws {
        let store = makeStore()
        let older = HistorySession(startedAt: Date(timeIntervalSince1970: 1), provider: .apple)
        let newer = HistorySession(startedAt: Date(timeIntervalSince1970: 2), provider: .tinyASR)
        try store.create(older)
        try store.create(newer)
        XCTAssertEqual(try store.sessions().map(\.id), [newer.id, older.id])
        try store.delete(newer.id)
        XCTAssertEqual(try store.sessions().map(\.id), [older.id])
        XCTAssertThrowsError(try store.saveCleanup(
            HistoryCleanup(text: "Fictional", model: "test"), sessionID: newer.id
        ))
        try store.deleteAll()
        XCTAssertTrue(try store.sessions().isEmpty)
        XCTAssertThrowsError(try store.detail(older.id))
    }

    func testSegmentMicrosSupersessionTimelineOrderAndEmptyRangeRejection() {
        let emptySubMicro = HistorySegment(TranscriptSegment(
            text: "空レンジ",
            range: Duration.nanoseconds(500)..<Duration.nanoseconds(500)
        ))
        XCTAssertNil(emptySubMicro.startMicros)
        XCTAssertNil(emptySubMicro.endMicros)

        let negative = HistorySegment(TranscriptSegment(
            text: "負レンジ",
            range: Duration.seconds(-1)..<Duration.seconds(1)
        ))
        XCTAssertNil(negative.startMicros)

        var detector = QuestionDetector()
        let t0 = ContinuousClock().now
        let first = detector.ingestFinalOutcome(
            TranscriptSegment(text: "前の発話", range: Duration.seconds(1)..<Duration.seconds(2)),
            at: t0
        )
        let refined = detector.ingestFinalOutcome(
            TranscriptSegment(text: "前の発話の訂正です", range: Duration.seconds(1)..<Duration.seconds(3)),
            at: t0.advanced(by: .seconds(1))
        )
        let equalStartLaterSeq = detector.ingestFinalOutcome(
            TranscriptSegment(text: "次の質問ですか？", range: Duration.seconds(1)..<Duration.seconds(4)),
            at: t0.advanced(by: .seconds(2))
        )
        let s1 = HistorySegment(first.acceptedSegment!)
        let s2 = HistorySegment(refined.acceptedSegment!)
        let s3 = HistorySegment(equalStartLaterSeq.acceptedSegment!)
        XCTAssertEqual(s1.acceptanceSequence, 1)
        XCTAssertEqual(s2.acceptanceSequence, 2)
        XCTAssertEqual(s2.replaces, [1])
        XCTAssertEqual(s3.acceptanceSequence, 3)

        let detail = HistoryDetail(
            session: HistorySession(startedAt: Date(timeIntervalSince1970: 100), provider: .tinyASR),
            events: [.segment(s3), .segment(s2), .segment(s1)],
            cleanup: nil
        )
        XCTAssertEqual(detail.allSegments.compactMap(\.acceptanceSequence), [1, 2, 3])
        XCTAssertEqual(detail.segments.compactMap(\.acceptanceSequence), [3])
        XCTAssertTrue(detail.rawTranscript.contains("[Superseded] 前の発話"))
    }

    func testAgyEffortExactModelIDsAndPersistence() {
        XCTAssertEqual(AgyEffort.high.modelID, "gemini-helium-high")
        XCTAssertEqual(AgyEffort.medium.modelID, "gemini-helium-medium")
        XCTAssertEqual(AgyEffort.low.modelID, "gemini-helium-low")
        XCTAssertEqual(AgyEffort.allCases, [.high, .medium, .low])

        let suite = "AgyEffortTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(AgyEffort.saved(from: defaults), .medium)
        defaults.set(AgyEffort.high.rawValue, forKey: AgyEffort.preferenceKey)
        XCTAssertEqual(AgyEffort.saved(from: defaults), .high)
        defaults.set(AgyEffort.low.rawValue, forKey: AgyEffort.preferenceKey)
        XCTAssertEqual(AgyEffort.saved(from: defaults), .low)
        defaults.set("invalid", forKey: AgyEffort.preferenceKey)
        XCTAssertEqual(AgyEffort.saved(from: defaults), .medium)
    }
}

final class HistoryCleanupPromptTests: XCTestCase {
    func testStrictCleanupResponseAndExactSlices() throws {
        let text = "架空の図書館🙂"
        let chunk = try XCTUnwrap(HistoryCleanupPrompt.pack([text]).first)
        XCTAssertEqual(try chunk.validate(#"{"items":[{"k":1,"text":"架空の図書館🙂。"}]}"#), [text + "。"])
        XCTAssertEqual(try chunk.validate(#"{"items":[{"text":"架空の図書館🙂？","k":1}]}"#), [text + "？"])
        XCTAssertEqual(try chunk.validate(#"{"items":[{"k":1,"text":"架空の図書館\uD83D\uDE42。"}]}"#), [text + "。"])
        for response in [
            #"{"items":[{"k":1,"k":1,"text":"架空の図書館🙂"}]}"#,
            #"{"items":[{"k":1,"text":"架空の図書館🙂","text":"架空の図書館🙂"}]}"#,
            #"{"items":[{"k":1,"text":"架空の図書館🙂"}],"items":[]}"#,
            #"{"items":[{"k":1,"text":"架空の図書館🙂","extra":false}]}"#,
            #"{"items":[{"k":1.0,"text":"架空の図書館🙂"}]}"#,
            #"{"items":[{"k":01,"text":"架空の図書館🙂"}]}"#,
            #"{"items":[{"k":1,"text":"架空の図書館🙂",}]}"#,
            #"{"items":[{"k":1,"text":"架空の美術館🙂"}]}"#,
            #"{"items":[{"k":2,"text":"架空の図書館🙂"}]}"#,
            #"{"items":[]}"#,
            #"```json\n{"items":[{"k":1,"text":"架空の図書館🙂"}]}\n```"#
        ] {
            XCTAssertThrowsError(try chunk.validate(response))
        }
        XCTAssertThrowsError(try HistoryCleanupPrompt.pack([]))
        XCTAssertThrowsError(try HistoryCleanupPrompt.pack(["   \n\t "]))

        let long = String(repeating: "架空。🙂\"\\", count: 2_000)
        let chunks = try HistoryCleanupPrompt.pack([long] + Array(repeating: text, count: 65))
        XCTAssertTrue(chunks.allSatisfy { $0.prompt.utf8.count <= 12 * 1024 && $0.slices.count <= 64 })
        let restored = chunks.flatMap { zip($0.segmentIndices, $0.slices) }
            .filter { $0.0 == 0 }.map(\.1).joined()
        XCTAssertEqual(Data(restored.utf8), Data(long.utf8))

        // Verify large (~11 KiB) single-chunk Japanese response validates cleanly without regex stack overflow.
        let largeChunk = try XCTUnwrap(chunks.first)
        let encoder = JSONEncoder()
        struct OutItem: Encodable { let k: Int; let text: String }
        struct OutPayload: Encodable { let items: [OutItem] }
        let largeJSON = String(
            decoding: try encoder.encode(OutPayload(items: largeChunk.slices.enumerated().map {
                OutItem(k: $0.offset + 1, text: $0.element)
            })),
            as: UTF8.self
        )
        XCTAssertEqual(try largeChunk.validate(largeJSON), largeChunk.slices)
    }
}
