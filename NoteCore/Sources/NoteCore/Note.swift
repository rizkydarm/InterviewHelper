import Foundation

public struct Note: Sendable, Equatable {
    public let id: NoteID
    public let title: String
    public let question: String?
    public let keywords: [String]
    public let points: [AnswerPoint]
    public let fullAnswer: String?
    public let body: String

    internal init(
        id: NoteID,
        title: String,
        question: String?,
        keywords: [String],
        points: [AnswerPoint],
        fullAnswer: String?,
        body: String
    ) {
        self.id = id
        self.title = title
        self.question = question
        self.keywords = keywords
        self.points = points
        self.fullAnswer = fullAnswer
        self.body = body
    }

    public var questionEntry: QuestionEntry? {
        guard let question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return QuestionEntry(id: id, question: question)
    }
}
