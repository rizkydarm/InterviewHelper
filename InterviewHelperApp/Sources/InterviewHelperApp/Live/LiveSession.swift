import Foundation
import NoteCore

enum MatchPhase: Sendable, Equatable {
    case idle
    case listening
    case matching(MatchToken)
    case fallback(MatchToken)
    case manual
}

protocol MatchClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(until deadline: ContinuousClock.Instant) async throws
}

struct SystemMatchClock: MatchClock {
    private let clock = ContinuousClock()

    init() {}

    var now: ContinuousClock.Instant {
        clock.now
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await clock.sleep(until: deadline)
    }
}

enum AutomaticMatchPhase: Sendable, Equatable {
    case idle
    case listening
    case matching(MatchToken)
    case fallback(MatchToken)
}

struct LiveSelectionState: Sendable, Equatable {
    let revision: UInt64
    let selectedID: NoteID
    let candidateIDs: [NoteID]
    let source: DisplaySource
    var expanded: Bool
    let isManualAuthoritative: Bool
}

struct MatchTimingRecord: Sendable, Equatable {
    let token: MatchToken
    let speechEnd: ContinuousClock.Instant
    let detectedEnd: ContinuousClock.Instant
    let deadline: ContinuousClock.Instant
    let decidedAt: ContinuousClock.Instant
    let publishedAt: ContinuousClock.Instant
    let publicationDelayedAfterDecision: Bool
}

struct ActiveQuestionState {
    let token: MatchToken
    let segment: TranscriptSegment
    let speechEnd: ContinuousClock.Instant
    let detectedEnd: ContinuousClock.Instant
    let deadline: ContinuousClock.Instant
    var decision: MatchDecision = .pending
    var decidedAt: ContinuousClock.Instant?
    var cachedLocalRank: [NoteID]?
    var localPublished: Bool = false
    var acpTask: Task<Void, Never>?
    var deadlineTask: Task<Void, Never>?
    var localRankTask: Task<Void, Never>?

    mutating func cancelTasks(includeLocalRank: Bool) {
        acpTask?.cancel()
        acpTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        if includeLocalRank {
            localRankTask?.cancel()
            localRankTask = nil
        }
    }
}

/// Off-main-actor worker for CPU-bound request projection and local keyword ranking.
actor LiveMatchWorker {
    init() {}

    func prepareRequest(transcript: String, notes: [Note]) -> MatchRequest? {
        MatchRequest.live(transcript: transcript, notes: notes)
    }

    func rankLocal(query: String, in notes: [Note], limit: Int) -> [RankedNote] {
        KeywordMatcher.rank(query, in: notes, limit: limit)
    }

    func rankSearchCandidates(query: String, in notes: [Note]) -> [Candidate] {
        let limit = notes.count
        guard limit > 0 else {
            return []
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        let ranked = KeywordMatcher.rank(trimmed, in: notes, limit: limit)
        var byID: [NoteID: Note] = [:]
        byID.reserveCapacity(notes.count)
        for note in notes {
            byID[note.id] = note
        }

        return ranked.compactMap { entry in
            guard let note = byID[entry.id] else {
                return nil
            }
            return Candidate(id: note.id, title: note.title)
        }
    }
}
