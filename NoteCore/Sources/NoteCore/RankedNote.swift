import Foundation

public struct RankedNote: Sendable, Equatable {
    public let id: NoteID
    public let score: Double

    internal init(id: NoteID, score: Double) {
        self.id = id
        self.score = score
    }
}
