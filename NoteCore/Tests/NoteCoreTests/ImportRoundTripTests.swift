import Foundation
import NoteCore
import XCTest

final class ImportRoundTripTests: XCTestCase {
    private func rehydrateSyntheticMarkdown(from notes: [Note]) -> String {
        var nextOrdinal = 1
        var markdown = ""

        for note in notes {
            let ordinal = Int(note.id.rawValue.dropFirst()) ?? nextOrdinal
            let gap = max(0, ordinal - nextOrdinal)
            for _ in 0..<gap {
                markdown.append("##\n")
            }
            markdown.append("## ")
            markdown.append(note.title)
            markdown.append("\n")
            if !note.body.isEmpty {
                markdown.append(note.body)
                markdown.append("\n")
            }
            nextOrdinal = ordinal + 1
        }
        return markdown
    }

    func testSampleFixtureRoundTripPreservesIDsOrderAndContent() throws {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/sample-notes.md")
        let markdown = try String(contentsOf: fixtureURL, encoding: .utf8)

        let original = MarkdownNoteParser.parse(markdown)
        let synthetic = rehydrateSyntheticMarkdown(from: original.notes)
        let reparsed = MarkdownNoteParser.parse(synthetic)

        XCTAssertEqual(reparsed.notes, original.notes)
        XCTAssertEqual(reparsed.notes.map(\.id.rawValue), ["n001", "n002", "n003", "n004", "n005", "n006"])

        // Missing-Q note (n002) stays locally searchable by title and excluded from ACP projection.
        let missingQ = try XCTUnwrap(reparsed.notes.first(where: { $0.id.rawValue == "n002" }))
        XCTAssertNil(missingQ.question)
        XCTAssertNil(missingQ.questionEntry)
        let hits = KeywordMatcher.rank("軌道植物園", in: reparsed.notes, limit: 3)
        XCTAssertEqual(hits.first?.id, missingQ.id)
        XCTAssertFalse(reparsed.notes.compactMap(\.questionEntry).contains(where: { $0.id == missingQ.id }))
    }

    func testSkippedUntitledSectionsAndVerbatimBodiesRoundTrip() {
        let markdown = "\u{FEFF}preamble before heading\r\n" +
            "##   \r\n" +
            "ignored inside untitled\r\n" +
            "## First Fictional Note\r\n" +
            "Q: First question?\r\n" +
            "Keywords: alpha, beta\r\n" +
            "- first starter\r\n" +
            "---\r\n" +
            "verbatim answer\r\n" +
            "---\r\n" +
            "Q: literal after separator\r\n" +
            "\r\n" +
            "##\r\n" +
            "## Second Fictional Note\r\n" +
            "Keywords: gamma\r\n" +
            "- second starter\r\n" +
            "\r\n"

        let original = MarkdownNoteParser.parse(markdown)
        XCTAssertEqual(original.notes.map(\.id.rawValue), ["n002", "n004"])

        // Surface diagnostics with expected severities, codes, lines, and sectionLines.
        let emptyTitles = original.diagnostics.filter { $0.code == .emptyTitle }
        XCTAssertEqual(emptyTitles.count, 2)
        XCTAssertTrue(emptyTitles.allSatisfy { $0.severity == .error })
        XCTAssertEqual(original.diagnostics.first(where: { $0.code == .preamble })?.line, 1)
        XCTAssertNil(original.diagnostics.first(where: { $0.code == .preamble })?.sectionLine)
        XCTAssertEqual(original.diagnostics.first(where: { $0.code == .missingQuestion })?.sectionLine, 14)

        let synthetic = rehydrateSyntheticMarkdown(from: original.notes)
        let reparsed = MarkdownNoteParser.parse(synthetic)
        XCTAssertEqual(reparsed.notes, original.notes)
    }
}
