import Foundation

public enum MatchResponseError: Error, Sendable, Equatable {
    case invalidJSON
    case invalidShape
    case invalidMatchedID
    case invalidAlternatives
    case invalidConfidence
}
