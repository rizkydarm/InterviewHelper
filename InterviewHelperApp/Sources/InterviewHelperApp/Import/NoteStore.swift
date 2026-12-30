import Foundation
import NoteCore

struct StoredDiagnostic: Sendable, Equatable {
    let severity: ImportDiagnostic.Severity
    let code: ImportDiagnostic.Code
    let line: Int
    let sectionLine: Int?
    let message: String

    init(
        severity: ImportDiagnostic.Severity,
        code: ImportDiagnostic.Code,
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

    init(_ diagnostic: ImportDiagnostic) {
        self.init(
            severity: diagnostic.severity,
            code: diagnostic.code,
            line: diagnostic.line,
            sectionLine: diagnostic.sectionLine,
            message: diagnostic.message
        )
    }
}

struct NoteSnapshot: Sendable, Equatable {
    let revision: UInt64
    let notes: [Note]
    let diagnostics: [StoredDiagnostic]

    init(revision: UInt64, notes: [Note], diagnostics: [StoredDiagnostic]) {
        self.revision = revision
        self.notes = notes
        self.diagnostics = diagnostics
    }
}

enum NoteStoreError: Error, Sendable, Equatable {
    case unreadable
    case invalidUTF8
    case rejected([StoredDiagnostic])
    case open
    case incompatibleSchema
    case corrupt
    case write
}

protocol NoteStore: Actor {
    func current() async throws -> NoteSnapshot
    func importFile(_ url: URL) async throws -> NoteSnapshot
}

enum ImportDisclosure {
    static let message =
        "The current transcript segment and explicit Q lines with IDs are sent to Google via agy. " +
        "Answers, complete notes, and audio stay local on your Mac."
}
