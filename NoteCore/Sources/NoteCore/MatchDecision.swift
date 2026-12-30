import Foundation

public struct MatchToken: Sendable, Equatable, Hashable {
    public let interview: UInt64
    public let question: UInt64
    public let revision: UInt64

    public init(interview: UInt64, question: UInt64, revision: UInt64) {
        self.interview = interview
        self.question = question
        self.revision = revision
    }
}

public enum MatchEvent: Sendable, Equatable {
    case validated(MatchSelection)
    case failed
    case expiry
    case invalidate
}

public enum MatchDecision: Sendable, Equatable {
    case pending
    case agy(MatchSelection)
    case local
    case discarded

    @available(macOS 13.0, *)
    public static let liveDeadlineDuration: Duration = .seconds(3)

    public var isTerminal: Bool {
        self != .pending
    }

    @available(macOS 13.0, *)
    public func applying(
        _ event: MatchEvent,
        token: MatchToken,
        active: MatchToken?,
        now: ContinuousClock.Instant,
        deadline: ContinuousClock.Instant
    ) -> MatchDecision {
        guard case .pending = self else {
            return self
        }
        guard let active, token == active else {
            return self
        }

        switch event {
        case .validated(let selection):
            if now <= deadline {
                return .agy(selection)
            }
            return .local
        case .failed:
            return .local
        case .expiry:
            if now >= deadline {
                return .local
            }
            return .pending
        case .invalidate:
            return .discarded
        }
    }
}

public extension MatchRequest {
    /// Builds an outbound request strictly from the detected transcript segment and explicit
    /// `Q:` entries projected by `Note.questionEntry` in file order.
    ///
    /// Returns `nil` when the transcript is blank, no notes have a valid `Q:` entry, or
    /// any `NoteID` is duplicated.
    static func live(transcript: String, notes: [Note]) -> MatchRequest? {
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let entries = notes.compactMap(\.questionEntry)
        guard !entries.isEmpty else {
            return nil
        }

        var seen = Set<NoteID>()
        seen.reserveCapacity(entries.count)
        for entry in entries {
            guard seen.insert(entry.id).inserted else {
                return nil
            }
        }

        return MatchRequest(transcript: transcript, questions: entries)
    }

    /// Exact set of note IDs eligible to be returned for this request.
    var allowedIDs: Set<NoteID> {
        Set(questions.map(\.id))
    }
}
