import Foundation

public enum MarkdownNoteParser: Sendable, Equatable {
    public static func == (lhs: MarkdownNoteParser, rhs: MarkdownNoteParser) -> Bool {
        true
    }

    public static func parse(_ markdown: String) -> ImportResult {
        let normalized = normalize(markdown)
        let lines = splitLines(normalized)

        var diagnostics: [ImportDiagnostic] = []
        var boundaries: [SectionBoundary] = []
        var firstPreambleLine: Int?

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            if let heading = parseSectionHeading(line) {
                let ordinal = boundaries.count + 1
                boundaries.append(
                    SectionBoundary(
                        ordinal: ordinal,
                        lineNumber: lineNumber,
                        lineIndex: index,
                        heading: heading
                    )
                )
            } else if boundaries.isEmpty && firstPreambleLine == nil && !isBlankLine(line) {
                firstPreambleLine = lineNumber
            }
        }

        if let preambleLine = firstPreambleLine {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .preamble,
                    line: preambleLine,
                    sectionLine: nil,
                    message: "Text before the first section heading was ignored."
                )
            )
        }

        if boundaries.isEmpty {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .error,
                    code: .noNotes,
                    line: 1,
                    sectionLine: nil,
                    message: "No usable note headings were found."
                )
            )
            return ImportResult(notes: [], diagnostics: sortDiagnostics(diagnostics))
        }

        var notes: [Note] = []

        for (boundaryIndex, boundary) in boundaries.enumerated() {
            let bodyStartIndex = boundary.lineIndex + 1
            let bodyEndIndex = (boundaryIndex + 1 < boundaries.count)
                ? boundaries[boundaryIndex + 1].lineIndex
                : lines.count

            switch boundary.heading {
            case .untitled:
                diagnostics.append(
                    ImportDiagnostic(
                        severity: .error,
                        code: .emptyTitle,
                        line: boundary.lineNumber,
                        sectionLine: boundary.lineNumber,
                        message: "Section heading is missing a title and was skipped."
                    )
                )

            case .titled(let title):
                let sectionLines = Array(lines[bodyStartIndex..<bodyEndIndex])
                let parsedNote = parseSection(
                    ordinal: boundary.ordinal,
                    headingLine: boundary.lineNumber,
                    title: title,
                    sectionLines: sectionLines,
                    diagnostics: &diagnostics
                )
                notes.append(parsedNote)
            }
        }

        if notes.isEmpty {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .error,
                    code: .noNotes,
                    line: 1,
                    sectionLine: nil,
                    message: "No usable note headings were found."
                )
            )
        }

        return ImportResult(notes: notes, diagnostics: sortDiagnostics(diagnostics))
    }

    // MARK: - Section Parsing

    private enum SectionHeading {
        case titled(String)
        case untitled
    }

    private struct SectionBoundary {
        let ordinal: Int
        let lineNumber: Int
        let lineIndex: Int
        let heading: SectionHeading
    }

    private enum PointParse {
        case starter(String)
        case empty
    }

    private static func parseSection(
        ordinal: Int,
        headingLine: Int,
        title: String,
        sectionLines: [String],
        diagnostics: inout [ImportDiagnostic]
    ) -> Note {
        let body = sectionLines.joined(separator: "\n")

        var question: String?
        var keywords: [String]?
        var starters: [String] = []
        var freeTextLines: [String] = []
        var separatorLineNumber: Int?
        var separatorIndex: Int?
        var inHeader = true

        for (offset, line) in sectionLines.enumerated() {
            let lineNumber = headingLine + 1 + offset

            if removingTrailingASCIISpaces(line) == "---" {
                separatorLineNumber = lineNumber
                separatorIndex = offset
                break
            }

            if isBlankLine(line) {
                continue
            }

            if let rawQuestion = stripASCIIPrefix("Q:", from: line) {
                if !inHeader {
                    diagnostics.append(
                        ImportDiagnostic(
                            severity: .warning,
                            code: .lateField,
                            line: lineNumber,
                            sectionLine: headingLine,
                            message: "Q: line appears after points or free text and was ignored."
                        )
                    )
                } else if question != nil {
                    diagnostics.append(
                        ImportDiagnostic(
                            severity: .warning,
                            code: .duplicateField,
                            line: lineNumber,
                            sectionLine: headingLine,
                            message: "Duplicate Q: line was ignored."
                        )
                    )
                } else {
                    let trimmed = trimFieldWhitespace(rawQuestion)
                    if trimmed.isEmpty {
                        diagnostics.append(
                            ImportDiagnostic(
                                severity: .warning,
                                code: .emptyField,
                                line: lineNumber,
                                sectionLine: headingLine,
                                message: "Q: line is empty."
                            )
                        )
                    } else {
                        question = trimmed
                    }
                }
                continue
            }

            if let rawKeywords = stripASCIIPrefix("Keywords:", from: line) {
                if !inHeader {
                    diagnostics.append(
                        ImportDiagnostic(
                            severity: .warning,
                            code: .lateField,
                            line: lineNumber,
                            sectionLine: headingLine,
                            message: "Keywords: line appears after points or free text and was ignored."
                        )
                    )
                } else if keywords != nil {
                    diagnostics.append(
                        ImportDiagnostic(
                            severity: .warning,
                            code: .duplicateField,
                            line: lineNumber,
                            sectionLine: headingLine,
                            message: "Duplicate Keywords: line was ignored."
                        )
                    )
                } else {
                    let trimmedWhole = trimFieldWhitespace(rawKeywords)
                    if trimmedWhole.isEmpty {
                        diagnostics.append(
                            ImportDiagnostic(
                                severity: .warning,
                                code: .emptyField,
                                line: lineNumber,
                                sectionLine: headingLine,
                                message: "Keywords: line is empty."
                            )
                        )
                    } else {
                        let rawItems = rawKeywords.split(
                            omittingEmptySubsequences: false,
                            whereSeparator: { $0 == "," || $0 == "、" }
                        )
                        var parsedKeywords: [String] = []
                        for item in rawItems {
                            let trimmedItem = trimFieldWhitespace(String(item))
                            if trimmedItem.isEmpty {
                                diagnostics.append(
                                    ImportDiagnostic(
                                        severity: .warning,
                                        code: .emptyKeyword,
                                        line: lineNumber,
                                        sectionLine: headingLine,
                                        message: "Empty keyword item was discarded."
                                    )
                                )
                            } else {
                                parsedKeywords.append(trimmedItem)
                            }
                        }
                        if !parsedKeywords.isEmpty {
                            keywords = parsedKeywords
                        }
                    }
                }
                continue
            }

            if let pointParse = parsePoint(line) {
                inHeader = false
                switch pointParse {
                case .starter(let starter):
                    starters.append(starter)
                case .empty:
                    diagnostics.append(
                        ImportDiagnostic(
                            severity: .warning,
                            code: .emptyPoint,
                            line: lineNumber,
                            sectionLine: headingLine,
                            message: "Empty bullet point was ignored."
                        )
                    )
                }
                continue
            }

            inHeader = false
            freeTextLines.append(line)
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .freeText,
                    line: lineNumber,
                    sectionLine: headingLine,
                    message: "Unstructured free text found before separator."
                )
            )
        }

        if question == nil {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .missingQuestion,
                    line: headingLine,
                    sectionLine: headingLine,
                    message: "Missing Q: line; note stays local until a question is added."
                )
            )
        }

        let resolvedKeywords: [String]
        if let acceptedKeywords = keywords {
            resolvedKeywords = acceptedKeywords
        } else {
            resolvedKeywords = []
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .missingKeywords,
                    line: headingLine,
                    sectionLine: headingLine,
                    message: "Missing Keywords: line."
                )
            )
        }

        let fullAnswer: String?
        if let sepIndex = separatorIndex, let sepLine = separatorLineNumber {
            let suffixSlice = sectionLines[(sepIndex + 1)...]
            let strippedSuffix = stripOuterBlankLines(Array(suffixSlice))
            if strippedSuffix.isEmpty {
                fullAnswer = nil
                diagnostics.append(
                    ImportDiagnostic(
                        severity: .warning,
                        code: .emptyFullAnswer,
                        line: sepLine,
                        sectionLine: headingLine,
                        message: "Full answer section after separator is empty."
                    )
                )
            } else {
                fullAnswer = strippedSuffix.joined(separator: "\n")
            }
        } else {
            fullAnswer = freeTextLines.isEmpty ? nil : freeTextLines.joined(separator: "\n")
        }

        if !resolvedKeywords.isEmpty && !starters.isEmpty && resolvedKeywords.count != starters.count {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .pointCountMismatch,
                    line: headingLine,
                    sectionLine: headingLine,
                    message: "Keyword count does not match sentence starter count."
                )
            )
        }

        let effectiveStarters: [String]
        if starters.isEmpty {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .missingPoints,
                    line: headingLine,
                    sectionLine: headingLine,
                    message: "No sentence starter bullets found."
                )
            )
            if let previewSource = firstPreviewSourceLine(
                freeTextLines: freeTextLines,
                fullAnswer: fullAnswer
            ) {
                effectiveStarters = [makePreviewStarter(from: previewSource)]
            } else {
                effectiveStarters = []
            }
        } else {
            effectiveStarters = starters
        }

        let pointCount = max(resolvedKeywords.count, effectiveStarters.count)
        var points: [AnswerPoint] = []
        points.reserveCapacity(pointCount)
        for index in 0..<pointCount {
            let keyword = index < resolvedKeywords.count ? resolvedKeywords[index] : nil
            let starter = index < effectiveStarters.count ? effectiveStarters[index] : nil
            points.append(AnswerPoint(keyword: keyword, starter: starter))
        }

        if points.isEmpty && fullAnswer == nil {
            diagnostics.append(
                ImportDiagnostic(
                    severity: .warning,
                    code: .emptyNote,
                    line: headingLine,
                    sectionLine: headingLine,
                    message: "Note has no answer points or full answer."
                )
            )
        }

        return Note(
            id: NoteID(ordinal: ordinal),
            title: title,
            question: question,
            keywords: resolvedKeywords,
            points: points,
            fullAnswer: fullAnswer,
            body: body
        )
    }

    // MARK: - Helpers

    private static func normalize(_ markdown: String) -> String {
        let scalars = markdown.unicodeScalars
        var index = scalars.startIndex
        let end = scalars.endIndex

        if index < end && scalars[index].value == 0xFEFF {
            index = scalars.index(after: index)
        }

        let lf: UnicodeScalar = "\n"
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.distance(from: index, to: end))

        while index < end {
            let scalar = scalars[index]
            if scalar.value == 0x0D {
                output.append(lf)
                let next = scalars.index(after: index)
                if next < end && scalars[next].value == 0x0A {
                    index = scalars.index(after: next)
                } else {
                    index = next
                }
            } else {
                output.append(scalar)
                index = scalars.index(after: index)
            }
        }

        return String(output)
    }

    private static func splitLines(_ normalized: String) -> [String] {
        guard !normalized.isEmpty else {
            return []
        }
        var content = normalized[...]
        if content.last == "\n" {
            content = content.dropLast()
        }
        guard !content.isEmpty else {
            return [""]
        }
        return content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func trimFieldWhitespace(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBlankLine(_ line: String) -> Bool {
        trimFieldWhitespace(line).isEmpty
    }

    private static func removingTrailingASCIISpaces(_ line: String) -> String {
        let utf8 = line.utf8
        var end = utf8.endIndex
        let start = utf8.startIndex
        while end > start {
            let prev = utf8.index(before: end)
            let byte = utf8[prev]
            if byte == 0x20 || byte == 0x09 {
                end = prev
            } else {
                break
            }
        }
        return String(String.UnicodeScalarView(line.unicodeScalars[..<end]))
    }

    private static func parseSectionHeading(_ line: String) -> SectionHeading? {
        let utf8 = line.utf8
        guard utf8.count >= 2 else {
            return nil
        }
        let i0 = utf8.startIndex
        let i1 = utf8.index(after: i0)
        guard utf8[i0] == 0x23 && utf8[i1] == 0x23 else {
            return nil
        }
        let i2 = utf8.index(after: i1)
        if i2 == utf8.endIndex {
            return .untitled
        }
        let thirdByte = utf8[i2]
        guard thirdByte == 0x20 || thirdByte == 0x09 else {
            return nil
        }
        let rest = String(String.UnicodeScalarView(line.unicodeScalars[i2...]))
        let trimmed = trimFieldWhitespace(rest)
        if trimmed.isEmpty {
            return .untitled
        }
        return .titled(trimmed)
    }

    private static func parsePoint(_ line: String) -> PointParse? {
        let utf8 = line.utf8
        guard let first = utf8.first, first == 0x2D else {
            return nil
        }
        let afterDash = utf8.index(after: utf8.startIndex)
        if afterDash == utf8.endIndex {
            return .empty
        }
        let secondByte = utf8[afterDash]
        guard secondByte == 0x20 || secondByte == 0x09 else {
            return nil
        }
        let rest = String(String.UnicodeScalarView(line.unicodeScalars[afterDash...]))
        let trimmed = trimFieldWhitespace(rest)
        if trimmed.isEmpty {
            return .empty
        }
        return .starter(trimmed)
    }

    private static func stripASCIIPrefix(_ prefix: String, from line: String) -> String? {
        let prefixUTF8 = prefix.utf8
        let lineUTF8 = line.utf8
        guard lineUTF8.count >= prefixUTF8.count else {
            return nil
        }
        var lineIndex = lineUTF8.startIndex
        for byte in prefixUTF8 {
            guard lineUTF8[lineIndex] == byte else {
                return nil
            }
            lineIndex = lineUTF8.index(after: lineIndex)
        }
        return String(String.UnicodeScalarView(line.unicodeScalars[lineIndex...]))
    }

    private static func stripOuterBlankLines(_ lines: [String]) -> [String] {
        var start = 0
        var end = lines.count
        while start < end && isBlankLine(lines[start]) {
            start += 1
        }
        while end > start && isBlankLine(lines[end - 1]) {
            end -= 1
        }
        return Array(lines[start..<end])
    }

    private static func firstPreviewSourceLine(
        freeTextLines: [String],
        fullAnswer: String?
    ) -> String? {
        for line in freeTextLines where !isBlankLine(line) {
            return line
        }
        if let fullAnswer {
            for line in fullAnswer.split(separator: "\n", omittingEmptySubsequences: false) {
                let text = String(line)
                if !isBlankLine(text) {
                    return text
                }
            }
        }
        return nil
    }

    private static func makePreviewStarter(from line: String) -> String {
        let trimmed = trimFieldWhitespace(line)
        if trimmed.count > 32 {
            return String(trimmed.prefix(32)) + "…"
        }
        return trimmed
    }

    private static func sortDiagnostics(_ diagnostics: [ImportDiagnostic]) -> [ImportDiagnostic] {
        diagnostics.sorted { lhs, rhs in
            if lhs.line != rhs.line {
                return lhs.line < rhs.line
            }
            return lhs.code.rawValue < rhs.code.rawValue
        }
    }
}
