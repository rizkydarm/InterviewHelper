import Foundation
import NoteCore
import Observation

@MainActor
@Observable
final class InterviewHistory {
    private static let retentionKey = "sessionHistoryExpireAfter30Days"
    private static let enabledKey = "sessionHistoryEnabled"
    private let defaults: UserDefaults
    private let writer: HistoryWriter
    private enum Mutation: Sendable {
        case create(HistorySession)
        case update(HistorySession)
        case event(UUID, UInt64, HistoryEvent)
        case close(HistorySession)

        var id: UUID {
            switch self {
            case .create(let session), .update(let session), .close(let session): session.id
            case .event(let id, _, _): id
            }
        }
    }
    private var pending: [(Mutation, Int)] = []
    private var pendingBytes = 0
    private var drainTask: Task<Void, Never>?
    private var failedSessions: Set<UUID> = []
    private var activeSession: HistorySession?
    private var captureAnchor: ContinuousClock.Instant?
    private var sequence: UInt64 = 0
    private var saveThisInterview = false
    private var startedThisInterview = false
    private var cleanupTask: Task<String, Error>?
    private var interviewInProgress = false
    var captureStatus: String {
        if errorMessage != nil && saveThisInterview { return "Incomplete" }
        if activeID != nil { return "Saving" }
        return saveThisInterview ? "Waiting for audio" : "Off"
    }
    private(set) var isEnabled: Bool
    private(set) var expiresAfter30Days: Bool
    private(set) var revision: UInt64 = 0
    private(set) var errorMessage: String?
    private(set) var cleaningID: UUID?
    private(set) var cleaningProgress: String?
    var activeID: UUID? { activeSession?.id }

    private enum CleanupFailure: Error {
        case timeout
        case transient
        case missingCLI
        case loggedOut
        case quota
        case protocolFailure
        case invalidResponse
        case invalidInput

        var isRetryable: Bool {
            switch self {
            case .timeout, .transient: true
            case .missingCLI, .loggedOut, .quota, .protocolFailure, .invalidResponse, .invalidInput: false
            }
        }

        var userMessage: String {
            switch self {
            case .timeout: "agy cleanup timed out. Try again when the connection is stable."
            case .transient: "agy cleanup was interrupted by a connection or process error. Try again."
            case .missingCLI: "agy CLI was not found. Choose the agy CLI in Settings and try again."
            case .loggedOut: "agy is signed out. Sign in with agy and try again."
            case .quota: "agy quota was exceeded. Try again later."
            case .protocolFailure: "agy could not complete the cleanup request with the selected model."
            case .invalidResponse: "agy returned an invalid cleanup response. Raw transcript is unchanged."
            case .invalidInput: "The selected transcript could not be packed within cleanup limits."
            }
        }
    }

    init(store: HistoryDatabase, defaults: UserDefaults = .standard) {
        self.writer = HistoryWriter(store: store)
        self.defaults = defaults
        self.expiresAfter30Days = defaults.object(forKey: Self.retentionKey) as? Bool ?? true
        self.isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    convenience init() {
        let files = FileManager.default
        let base = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let root = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "InterviewNoteHelper", isDirectory: true)
            .appendingPathComponent("History", isDirectory: true)
        self.init(store: HistoryDatabase(root: root))
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
        isEnabled = enabled
    }

    func beginInterview() {
        cancelCleanup()
        interviewInProgress = true
        saveThisInterview = isEnabled
        startedThisInterview = false
        errorMessage = nil
    }

    func start(provider: TranscriptionProviderKind, selected: TranscriptionProviderKind?) {
        guard saveThisInterview, !startedThisInterview else { return }
        startedThisInterview = true
        var session = HistorySession(provider: provider)
        session.selectedProvider = selected
        sequence = 0
        captureAnchor = ContinuousClock().now
        activeSession = session
        enqueue(.create(session))
    }

    func selectProvider(_ provider: TranscriptionProviderKind) {
        guard var session = activeSession, !failedSessions.contains(session.id) else { return }
        session.selectedProvider = provider
        activeSession = session
        enqueue(.update(session))
    }

    var elapsedMicros: Int64? {
        captureAnchor.flatMap {
            HistorySegment.microseconds($0.duration(to: ContinuousClock().now), roundUp: false)
        }
    }

    func append(_ event: HistoryEvent) {
        guard let id = activeID, !failedSessions.contains(id) else { return }
        let bytes: Int
        switch event {
        case .segment(let segment):
            guard segment.acceptanceSequence != nil,
                  let start = segment.startMicros, let end = segment.endMicros, start < end,
                  !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                markIncomplete(id)
                return
            }
            bytes = segment.text.utf8.count
        case .question, .match: bytes = 0
        }
        guard pending.count < 256, bytes <= 1_048_576 - pendingBytes else {
            markIncomplete(id)
            return
        }
        enqueue(.event(id, sequence, event), bytes: bytes)
        sequence += 1
    }

    func end(interrupted: Bool = false) {
        interviewInProgress = false
        guard var session = activeSession else { return }
        activeSession = nil
        session.endedAt = Date()
        session.interrupted = interrupted
        enqueue(.close(session))
    }

    func sessions() async throws -> [HistorySession] {
        try await enforceRetention()
        return try await writer.perform { try $0.sessions() }
    }

    func setRetention(_ enabled: Bool) async {
        expiresAfter30Days = enabled
        defaults.set(enabled, forKey: Self.retentionKey)
        await refreshRetention()
    }

    func refreshRetention() async {
        do {
            try await enforceRetention()
            revision &+= 1
        } catch {
            errorMessage = "Could not apply session history retention."
        }
    }

    func expirableSessionCount() async -> Int {
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        return (try? await writer.perform { try $0.expirableCount(before: cutoff) }) ?? 0
    }

    private func enforceRetention() async throws {
        guard expiresAfter30Days else { return }
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        try await writer.perform { try $0.expire(before: cutoff) }
    }

    func waitForDrain() async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while drainTask != nil, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func detail(_ id: UUID) async throws -> HistoryDetail {
        try await enforceRetention()
        return try await writer.perform { try $0.detail(id) }
    }

    func delete(_ id: UUID) async {
        guard activeID == nil else { return }
        if cleaningID == id { cancelCleanup() }
        await drainTask?.value
        do {
            try await writer.perform { try $0.delete(id) }
            revision &+= 1
        } catch {
            errorMessage = "Could not delete session history."
        }
    }

    func deleteAll() async {
        guard activeID == nil else { return }
        cancelCleanup()
        await drainTask?.value
        do {
            try await writer.perform { try $0.deleteAll() }
            revision &+= 1
        } catch {
            errorMessage = "Could not delete session history."
        }
    }

    private func enqueue(_ mutation: Mutation, bytes: Int = 0) {
        pending.append((mutation, bytes))
        pendingBytes += bytes
        guard drainTask == nil else { return }
        drainTask = Task { await drain() }
    }

    private func drain() async {
        var writeFailures: Set<UUID> = []
        while !pending.isEmpty {
            let (mutation, bytes) = pending.removeFirst()
            let id = mutation.id
            let failed = writeFailures.contains(id)
            let incomplete = failedSessions.contains(id)
            do {
                try await writer.perform { store in
                    switch mutation {
                    case .create(let session): try store.create(session)
                    case .update(let session):
                        if !failed { try store.update(session) }
                    case .event(let id, let sequence, let event):
                        if !failed { try store.append(event, sessionID: id, sequence: sequence) }
                    case .close(var session):
                        session.interrupted = incomplete || session.interrupted == true
                        if !failed || (try? store.detail(id)) != nil { try store.update(session) }
                    }
                }
                revision &+= 1
            } catch {
                writeFailures.insert(id)
                markIncomplete(id)
            }
            pendingBytes -= bytes
            if case .close = mutation {
                failedSessions.remove(id)
                writeFailures.remove(id)
            }
        }
        drainTask = nil
    }

    private func markIncomplete(_ id: UUID) {
        failedSessions.insert(id)
        errorMessage = "Session history is incomplete. The saved portion is still available."
    }

    var canClean: Bool { !interviewInProgress && cleaningID == nil }

    func cancelCleanup() {
        cleanupTask?.cancel()
        cleanupAuthorization = nil
    }

    private var cleanupAuthorization: UUID?

    func cleanup(_ id: UUID, reviewed: [HistorySegment], excluded: Set<Int>, cliPath: String?) async {
        guard canClean, !reviewed.isEmpty, excluded.count < reviewed.count else { return }
        cleaningID = id
        cleaningProgress = "Preparing…"
        let authorization = UUID()
        cleanupAuthorization = authorization
        errorMessage = nil
        defer {
            cleaningID = nil
            cleaningProgress = nil
            cleanupTask = nil
            cleanupAuthorization = nil
        }
        do {
            let detail = try await detail(id)
            guard !interviewInProgress, cleanupAuthorization == authorization, detail.segments == reviewed else { return }
            let model = AgyEffort.saved.modelID
            let task = Task.detached { [weak self] in
                let included = reviewed.indices.filter { !excluded.contains($0) }
                let chunks: [HistoryCleanupPrompt.Chunk]
                do {
                    chunks = try HistoryCleanupPrompt.pack(included.map { reviewed[$0].text })
                } catch {
                    throw CleanupFailure.invalidInput
                }
                guard !chunks.isEmpty else { throw CleanupFailure.invalidInput }
                var cleaned = Array(repeating: "", count: reviewed.count)
                for (chunkOffset, chunk) in chunks.enumerated() {
                    try Task.checkCancellation()
                    let progress = "Chunk \(chunkOffset + 1) of \(chunks.count)"
                    await MainActor.run {
                        if self?.cleanupAuthorization == authorization {
                            self?.cleaningProgress = progress
                        }
                    }
                    let response: String
                    do {
                        response = try await Self.requestCleanup(chunk.prompt, cliPath: cliPath, model: model)
                    } catch let failure as CleanupFailure where failure.isRetryable {
                        try await Task.sleep(for: .seconds(2))
                        try Task.checkCancellation()
                        response = try await Self.requestCleanup(chunk.prompt, cliPath: cliPath, model: model)
                    }
                    let validatedParts: [String]
                    do {
                        validatedParts = try chunk.validate(response)
                    } catch {
                        throw CleanupFailure.invalidResponse
                    }
                    for (index, part) in zip(chunk.segmentIndices, validatedParts) {
                        cleaned[included[index]] += part
                    }
                }
                try Task.checkCancellation()
                return reviewed.enumerated().map { index, segment in
                    let text = excluded.contains(index) ? "[Raw] " + segment.text : cleaned[index]
                    return "[\(segment.timestamp)] \(text)"
                }.joined(separator: "\n")
            }
            cleanupTask = task
            let cleaned = try await task.value
            guard !task.isCancelled, !interviewInProgress, cleanupAuthorization == authorization else { return }
            let cleanup = HistoryCleanup(text: cleaned, model: model)
            try await taskCancellationGate(task, sessionID: id, cleanup: cleanup)
            revision &+= 1
        } catch is CancellationError {
            return
        } catch let failure as CleanupFailure {
            errorMessage = failure.userMessage
        } catch {
            errorMessage = "agy could not clean the transcript. Check the CLI and account, then try again."
        }
    }

    private func taskCancellationGate(_ task: Task<String, Error>, sessionID: UUID, cleanup: HistoryCleanup) async throws {
        try await writer.perform { store in
            guard !task.isCancelled else { throw CancellationError() }
            try store.saveCleanup(cleanup, sessionID: sessionID)
        }
    }

    private nonisolated static func requestCleanup(_ prompt: String, cliPath: String?, model: String) async throws -> String {
        let client = ACPClient(modelID: model)
        return try await withTaskCancellationHandler {
            let statuses = await client.start(generation: 1, cliPath: cliPath)
            do {
                let text = try await withThrowingTaskGroup(of: String.self) { group in
                    group.addTask {
                        for await status in statuses {
                            try Task.checkCancellation()
                            switch status {
                            case .starting:
                                continue
                            case .ready:
                                do {
                                    return try await client.cleanTranscript(prompt: prompt)
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch MatchTransportError.timeout {
                                    throw CleanupFailure.timeout
                                } catch MatchTransportError.quotaExceeded {
                                    throw CleanupFailure.quota
                                } catch MatchTransportError.protocolFailure {
                                    throw CleanupFailure.protocolFailure
                                } catch MatchTransportError.unavailable, MatchTransportError.offline, MatchTransportError.processFailed {
                                    throw CleanupFailure.transient
                                } catch {
                                    throw CleanupFailure.transient
                                }
                            case .missingCLI:
                                throw CleanupFailure.missingCLI
                            case .loggedOut:
                                throw CleanupFailure.loggedOut
                            case .quota:
                                throw CleanupFailure.quota
                            case .offline, .stopped:
                                throw CleanupFailure.transient
                            case .error(let failure):
                                switch failure {
                                case .protocolFailure: throw CleanupFailure.protocolFailure
                                case .quotaExceeded: throw CleanupFailure.quota
                                case .timeout: throw CleanupFailure.timeout
                                case .unavailable, .offline, .processFailed: throw CleanupFailure.transient
                                }
                            }
                        }
                        throw CleanupFailure.transient
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(60))
                        await client.stop(generation: 2)
                        throw CleanupFailure.timeout
                    }
                    defer { group.cancelAll() }
                    guard let result = try await group.next() else {
                        throw CleanupFailure.transient
                    }
                    return result
                }
                await client.stop(generation: 2)
                return text
            } catch {
                await client.stop(generation: 2)
                throw error
            }
        } onCancel: {
            Task { await client.stop(generation: 2) }
        }
    }
}
