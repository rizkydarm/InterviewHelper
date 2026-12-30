import Foundation

public struct ImportDiagnostic: Sendable, Equatable {
    public enum Severity: String, Sendable, Equatable {
        case error
        case warning
    }

    public enum Code: String, Sendable, Equatable {
        case noNotes
        case emptyTitle
        case preamble
        case missingQuestion
        case missingKeywords
        case emptyField
        case duplicateField
        case lateField
        case emptyKeyword
        case emptyPoint
        case freeText
        case missingPoints
        case pointCountMismatch
        case emptyFullAnswer
        case emptyNote
    }

    public let severity: Severity
    public let code: Code
    public let line: Int
    public let sectionLine: Int?
    public let message: String

    internal init(
        severity: Severity,
        code: Code,
        line: Int,
        sectionLine: Int?,
        message: String
    ) {
        self.severity = severity
        self.code = code
        self.line = line
        self.sectionLine = sectionLine
        self.message = message
    }
}
