import Foundation

public struct MatchRequest: Sendable, Equatable {
    public let transcript: String
    public let questions: [QuestionEntry]

    public init(transcript: String, questions: [QuestionEntry]) {
        self.transcript = transcript
        self.questions = questions
    }
}
