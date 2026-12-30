import Foundation
import NoteCore

struct Candidate: Sendable, Equatable, Identifiable {
    let id: NoteID
    let title: String
}
