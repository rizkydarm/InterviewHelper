import NoteCore

protocol MatchTransport: Sendable {
    func match(
        _ request: MatchRequest,
        canDispatch: @escaping @Sendable () -> Bool
    ) async throws -> MatchSelection
}

extension MatchTransport {
    func match(_ request: MatchRequest) async throws -> MatchSelection {
        try await match(request, canDispatch: { true })
    }
}

enum MatchTransportError: Error, Sendable, Equatable {
    case unavailable, offline, quotaExceeded, processFailed, protocolFailure, timeout
}

enum ACPStatus: Sendable, Equatable {
    case stopped, starting, ready, missingCLI, loggedOut, offline, quota
    case error(MatchTransportError)
}

protocol ACPTransport: Actor, MatchTransport {
    func start(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus>
    func restart(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus>
    func stop(generation: UInt64) async
}
