import Foundation

public struct MatchSelection: Sendable, Equatable {
    public let matchedID: NoteID
    public let alternatives: [NoteID]
    public let confidence: Double

    internal init(matchedID: NoteID, alternatives: [NoteID], confidence: Double) {
        self.matchedID = matchedID
        self.alternatives = alternatives
        self.confidence = confidence
    }
}
