import Foundation

public struct QuestionEntry: Sendable, Equatable {
    public let id: NoteID
    public let question: String

    internal init(id: NoteID, question: String) {
        self.id = id
        self.question = question
    }
}
