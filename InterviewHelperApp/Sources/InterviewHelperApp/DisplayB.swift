import Foundation
import NoteCore

struct DisplayB: Sendable, Equatable {
    let id: NoteID
    let title: String
    let transcript: String?
    let rows: [DisplayRow]
    let source: DisplaySource
    let candidates: [Candidate]
}
