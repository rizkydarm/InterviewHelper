import Foundation
import NoteCore
import os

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

/// Lock-protected monotonic version tracker used to skip obsolete queued search work
/// without hopping back to the main actor.
final class LatestVersionTracker: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    func set(_ version: UInt64) {
        lock.withLock { $0 = version }
    }

    func matches(_ version: UInt64) -> Bool {
        lock.withLock { $0 == version }
    }
}

/// Off-main-actor execution boundary separating ACP request preparation, local fallback ranking,
/// and manual search ranking so independent work never serializes behind one actor.
protocol LiveMatchWorkExecutor: Sendable {
    func prepareRequest(transcript: String, notes: [Note]) async -> MatchRequest?
    func rankLocal(query: String, in notes: [Note], limit: Int) async -> [RankedNote]
    func rankSearchCandidates(
        query: String,
        in notes: [Note],
        version: UInt64,
        isCurrent: @escaping @Sendable (UInt64) -> Bool
    ) async -> [Candidate]?
}

/// Independent off-main-actor workers so slow local ranking or obsolete manual searches
/// cannot block ACP request preparation.
struct ConcurrentLiveMatchWorker: LiveMatchWorkExecutor {
    private actor RequestPreparer {
        func prepare(transcript: String, notes: [Note]) -> MatchRequest? {
            guard !Task.isCancelled else {
                return nil
            }
            return MatchRequest.live(transcript: transcript, notes: notes)
        }
    }

    private actor LocalRanker {
        func rank(query: String, in notes: [Note], limit: Int) -> [RankedNote] {
            guard !Task.isCancelled else {
                return []
            }
            return KeywordMatcher.rank(query, in: notes, limit: limit)
        }
    }

    private actor SearchRanker {
        func rank(
            query: String,
            in notes: [Note],
            version: UInt64,
            isCurrent: @Sendable (UInt64) -> Bool
        ) -> [Candidate]? {
            guard !Task.isCancelled, isCurrent(version) else {
                return nil
            }
            let limit = notes.count
            guard limit > 0 else {
                return []
            }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return []
            }

            let ranked = KeywordMatcher.rank(trimmed, in: notes, limit: limit)
            guard !Task.isCancelled, isCurrent(version) else {
                return nil
            }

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

    private let requestPreparer = RequestPreparer()
    private let localRanker = LocalRanker()
    private let searchRanker = SearchRanker()

    init() {}

    func prepareRequest(transcript: String, notes: [Note]) async -> MatchRequest? {
        await requestPreparer.prepare(transcript: transcript, notes: notes)
    }

    func rankLocal(query: String, in notes: [Note], limit: Int) async -> [RankedNote] {
        await localRanker.rank(query: query, in: notes, limit: limit)
    }

    func rankSearchCandidates(
        query: String,
        in notes: [Note],
        version: UInt64,
        isCurrent: @escaping @Sendable (UInt64) -> Bool
    ) async -> [Candidate]? {
        await searchRanker.rank(
            query: query,
            in: notes,
            version: version,
            isCurrent: isCurrent
        )
    }
}
