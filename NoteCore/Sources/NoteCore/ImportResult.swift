import Foundation

public struct ImportResult: Sendable, Equatable {
    public let notes: [Note]
    public let diagnostics: [ImportDiagnostic]

    internal init(notes: [Note], diagnostics: [ImportDiagnostic]) {
        self.notes = notes
        self.diagnostics = diagnostics
    }
}
