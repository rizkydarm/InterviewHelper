import Foundation
import NoteCore

struct ACPClientConfiguration: Sendable, Equatable {
    let maxFrameBytes: Int
    let maxResponseBytes: Int
    let cancelDrainTimeoutNanoseconds: UInt64
    let handshakeTimeoutNanoseconds: UInt64
    let backoffNanoseconds: [UInt64]
    let maxConsecutiveRecoveryFailures: Int

    static let `default` = ACPClientConfiguration(
        maxFrameBytes: ACPProtocolConstants.defaultMaxFrameBytes,
        maxResponseBytes: ACPProtocolConstants.defaultMaxResponseBytes,
        cancelDrainTimeoutNanoseconds: 2_000_000_000,
        handshakeTimeoutNanoseconds: 15_000_000_000,
        backoffNanoseconds: [
            500_000_000,
            1_000_000_000,
            2_000_000_000,
            4_000_000_000,
            8_000_000_000,
        ],
        maxConsecutiveRecoveryFailures: 5
    )
}

actor ACPClient: ACPTransport {
    private struct HandshakeRPCFailure: Error, Sendable {
        let error: ACPRPCError
    }

    private struct HandshakeState {
        let expectedRPCID: ACPRPCID
        var continuation: CheckedContinuation<ACPJSONValue, Error>?
        var bufferedResult: Result<ACPJSONValue, Error>?
        var resolved: Bool = false
        var watchdogTask: Task<Void, Never>?
    }

    private struct ActiveTurn {
        let token: ACPGenerationToken
        let rpcID: ACPRPCID
        var reducer: ACPTurnReducer
        var continuation: CheckedContinuation<MatchSelection, Error>?
    }

    private struct DrainingTurn {
        let token: ACPGenerationToken
        var reducer: ACPTurnReducer
        var watchdogTask: Task<Void, Never>?
    }

    private enum IncarnationPhase {
        case handshaking(HandshakeState)
        case ready(sessionID: String)
        case busy(sessionID: String, turn: ActiveTurn)
        case drainingCancel(sessionID: String, turn: DrainingTurn)
    }

    private struct Incarnation {
        let id: UInt64
        var commandGeneration: UInt64
        let child: any ACPChildProcess
        var decoder: ACPFrameDecoder
        var readerTask: Task<Void, Never>?
        var phase: IncarnationPhase
    }

    private struct HandshakeResultKey: Hashable {
        let incarnationID: UInt64
        let rpcID: ACPRPCID
    }

    private let childFactory: any ACPChildFactory
    private let configuration: ACPClientConfiguration
    private let sleep: @Sendable (UInt64) async throws -> Void

    private var latestCommandGeneration: UInt64? = nil
    private var desiredCLIPath: String? = nil
    private var status: ACPStatus = .stopped
    private var statusContinuation: AsyncStream<ACPStatus>.Continuation? = nil

    private var incarnationCounter: UInt64 = 0
    private var turnCounter: UInt64 = 0
    private var rpcIDCounter: Int64 = 0
    private var consecutiveRecoveryFailures: Int = 0

    private var incarnation: Incarnation? = nil
    private var startupTask: Task<Void, Never>? = nil
    private var recoveryTask: Task<Void, Never>? = nil

    private var finishedTurnResults: [ACPGenerationToken: Result<MatchSelection, Error>] = [:]
    private var finishedHandshakeResults: [HandshakeResultKey: Result<ACPJSONValue, Error>] = [:]

    init() {
        self.childFactory = LiveACPChildFactory()
        self.configuration = .default
        self.sleep = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    }

    init(
        childFactory: any ACPChildFactory,
        configuration: ACPClientConfiguration = .default,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.childFactory = childFactory
        self.configuration = configuration
        self.sleep = sleep
    }

    // MARK: - ACPTransport lifecycle

    func start(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus> {
        guard isNewerGeneration(generation) else {
            return makeFinishedStream()
        }

        latestCommandGeneration = generation
        let stream = replaceStatusStream()

        if var current = incarnation,
           desiredCLIPath == cliPath,
           (status == .ready || status == .starting) {
            current.commandGeneration = generation
            incarnation = current
            statusContinuation?.yield(status)
            return stream
        }

        desiredCLIPath = cliPath
        consecutiveRecoveryFailures = 0
        cancelBackgroundTasks()
        let oldChild = detachIncarnation(failingWaitersWith: MatchTransportError.unavailable)
        if let oldChild {
            Task { await oldChild.terminate() }
        }

        status = .starting
        statusContinuation?.yield(.starting)
        startupTask = Task {
            await self.startIncarnation(commandGeneration: generation, cliPath: cliPath)
        }
        return stream
    }

    func restart(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus> {
        guard isNewerGeneration(generation) else {
            return makeFinishedStream()
        }

        latestCommandGeneration = generation
        desiredCLIPath = cliPath
        consecutiveRecoveryFailures = 0
        let stream = replaceStatusStream()

        cancelBackgroundTasks()
        let oldChild = detachIncarnation(failingWaitersWith: MatchTransportError.unavailable)
        if let oldChild {
            Task { await oldChild.terminate() }
        }

        status = .starting
        statusContinuation?.yield(.starting)
        startupTask = Task {
            await self.startIncarnation(commandGeneration: generation, cliPath: cliPath)
        }
        return stream
    }

    func stop(generation: UInt64) async {
        guard isNewerGeneration(generation) else {
            return
        }

        latestCommandGeneration = generation
        desiredCLIPath = nil
        consecutiveRecoveryFailures = 0
        cancelBackgroundTasks()

        let oldChild = detachIncarnation(failingWaitersWith: MatchTransportError.unavailable)
        if status != .stopped {
            status = .stopped
            statusContinuation?.yield(.stopped)
        }
        statusContinuation?.finish()
        statusContinuation = nil

        if let oldChild {
            await oldChild.terminate()
        }
    }

    // MARK: - MatchTransport

    func match(_ request: MatchRequest) async throws -> MatchSelection {
        try Task.checkCancellation()

        let validated: ACPValidatedMatchRequest
        do {
            validated = try ACPRequestValidator.validate(request)
        } catch {
            throw MatchTransportError.protocolFailure
        }

        guard var current = incarnation else {
            throw transportErrorForUnavailableState()
        }

        guard case .ready(let sessionID) = current.phase else {
            throw MatchTransportError.unavailable
        }

        let turnID = nextTurnID()
        let rpcID = ACPRPCID.int(nextRPCID())
        let token = ACPGenerationToken(
            command: current.commandGeneration,
            incarnation: current.id,
            turn: turnID
        )

        let payload: Data
        do {
            payload = try ACPFrameEncoder.encodeSessionPrompt(
                id: rpcID,
                sessionID: sessionID,
                text: validated.promptText
            )
        } catch {
            throw MatchTransportError.protocolFailure
        }

        let reducer = ACPTurnReducer(
            generation: token,
            sessionID: sessionID,
            rpcID: rpcID,
            allowedIDs: validated.allowedIDs,
            maxResponseBytes: configuration.maxResponseBytes
        )

        current.phase = .busy(
            sessionID: sessionID,
            turn: ActiveTurn(
                token: token,
                rpcID: rpcID,
                reducer: reducer,
                continuation: nil
            )
        )
        incarnation = current
        let child = current.child

        return try await withTaskCancellationHandler {
            Task {
                do {
                    try await child.write(payload)
                } catch {
                    await self.handleTurnWriteFailure(token: token)
                }
            }
            return try await awaitTurnResult(token: token)
        } onCancel: {
            Task {
                await self.cancelTurn(token: token)
            }
        }
    }

    // MARK: - Startup and handshake

    private func startIncarnation(commandGeneration: UInt64, cliPath: String?) async {
        guard latestCommandGeneration == commandGeneration else {
            return
        }

        guard let executablePath = childFactory.resolveExecutable(preferredPath: cliPath) else {
            setStatus(.missingCLI)
            return
        }

        let spawned: ACPChildSpawnResult
        do {
            spawned = try childFactory.spawn(executablePath: executablePath)
        } catch {
            setStatus(.error(.processFailed))
            scheduleRecovery(for: commandGeneration, cliPath: cliPath)
            return
        }

        guard latestCommandGeneration == commandGeneration else {
            await spawned.child.terminate()
            return
        }

        let incarnationID = nextIncarnationID()
        let initialHandshake = HandshakeState(
            expectedRPCID: .int(0),
            continuation: nil,
            bufferedResult: nil,
            watchdogTask: nil
        )
        var newIncarnation = Incarnation(
            id: incarnationID,
            commandGeneration: commandGeneration,
            child: spawned.child,
            decoder: ACPFrameDecoder(maxFrameBytes: configuration.maxFrameBytes),
            readerTask: nil,
            phase: .handshaking(initialHandshake)
        )

        let child = spawned.child
        newIncarnation.readerTask = Task {
            for await event in child.events {
                if Task.isCancelled { break }
                await self.handleChildEvent(event, incarnationID: incarnationID)
            }
            await self.handleChildStreamEnded(incarnationID: incarnationID)
        }
        incarnation = newIncarnation

        do {
            let initID = ACPRPCID.int(nextRPCID())
            let initPayload = try ACPFrameEncoder.encodeInitialize(id: initID)
            let initResult = try await performHandshakeRPC(
                incarnationID: incarnationID,
                rpcID: initID,
                payload: initPayload,
                child: child
            )
            _ = try ACPHandshakeParser.parseInitializeResult(initResult)

            guard isCurrentIncarnation(incarnationID, commandGeneration: commandGeneration) else {
                return
            }

            let sessionNewID = ACPRPCID.int(nextRPCID())
            let sessionNewPayload = try ACPFrameEncoder.encodeSessionNew(
                id: sessionNewID,
                cwd: spawned.workingDirectoryPath
            )
            let sessionNewResult = try await performHandshakeRPC(
                incarnationID: incarnationID,
                rpcID: sessionNewID,
                payload: sessionNewPayload,
                child: child
            )
            let sessionID = try ACPHandshakeParser.parseSessionNewResult(sessionNewResult)

            guard isCurrentIncarnation(incarnationID, commandGeneration: commandGeneration) else {
                return
            }

            let setModelID = ACPRPCID.int(nextRPCID())
            let setModelPayload = try ACPFrameEncoder.encodeSessionSetModel(
                id: setModelID,
                sessionID: sessionID,
                modelID: ACPProtocolConstants.requiredModelID
            )
            let setModelResult = try await performHandshakeRPC(
                incarnationID: incarnationID,
                rpcID: setModelID,
                payload: setModelPayload,
                child: child
            )
            try ACPHandshakeParser.validateSetModelResult(
                setModelResult,
                expectedModelID: ACPProtocolConstants.requiredModelID
            )

            guard var active = incarnation,
                  active.id == incarnationID,
                  latestCommandGeneration == commandGeneration else {
                return
            }

            active.phase = .ready(sessionID: sessionID)
            incarnation = active
            consecutiveRecoveryFailures = 0
            setStatus(.ready)
        } catch let rpcFailure as HandshakeRPCFailure {
            guard isCurrentIncarnation(incarnationID, commandGeneration: commandGeneration) else {
                return
            }
            let category = ACPHandshakeParser.classifyError(rpcFailure.error)
            switch category {
            case .loggedOut:
                retireIncarnation(expectedID: incarnationID, newStatus: .loggedOut, scheduleRecovery: false)
            case .offline:
                retireIncarnation(expectedID: incarnationID, newStatus: .offline, scheduleRecovery: true)
            case .quotaExceeded:
                retireIncarnation(expectedID: incarnationID, newStatus: .quota, scheduleRecovery: false)
            case .cancelled, .protocolFailure:
                retireIncarnation(expectedID: incarnationID, newStatus: .error(.protocolFailure), scheduleRecovery: true)
            }
        } catch _ as ACPHandshakeError {
            guard isCurrentIncarnation(incarnationID, commandGeneration: commandGeneration) else {
                return
            }
            retireIncarnation(expectedID: incarnationID, newStatus: .error(.protocolFailure), scheduleRecovery: true)
        } catch let transportError as MatchTransportError {
            guard isCurrentIncarnation(incarnationID, commandGeneration: commandGeneration) else {
                return
            }
            retireIncarnation(expectedID: incarnationID, newStatus: .error(transportError), scheduleRecovery: true)
        } catch {
            guard isCurrentIncarnation(incarnationID, commandGeneration: commandGeneration) else {
                return
            }
            retireIncarnation(expectedID: incarnationID, newStatus: .error(.protocolFailure), scheduleRecovery: true)
        }
    }

    private func performHandshakeRPC(
        incarnationID: UInt64,
        rpcID: ACPRPCID,
        payload: Data,
        child: any ACPChildProcess
    ) async throws -> ACPJSONValue {
        guard var current = incarnation, current.id == incarnationID else {
            throw MatchTransportError.unavailable
        }

        if case .handshaking(let previous) = current.phase {
            previous.watchdogTask?.cancel()
        }

        let watchdog = Task { [sleep = self.sleep, timeout = self.configuration.handshakeTimeoutNanoseconds] in
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            await self.handleHandshakeTimeout(incarnationID: incarnationID, rpcID: rpcID)
        }

        current.phase = .handshaking(
            HandshakeState(
                expectedRPCID: rpcID,
                continuation: nil,
                bufferedResult: nil,
                watchdogTask: watchdog
            )
        )
        incarnation = current

        Task {
            do {
                try await child.write(payload)
            } catch {
                await self.handleHandshakeWriteFailure(incarnationID: incarnationID, rpcID: rpcID)
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            attachHandshakeWaiter(continuation, incarnationID: incarnationID, rpcID: rpcID)
        }
    }

    private func attachHandshakeWaiter(
        _ continuation: CheckedContinuation<ACPJSONValue, Error>,
        incarnationID: UInt64,
        rpcID: ACPRPCID
    ) {
        let key = HandshakeResultKey(incarnationID: incarnationID, rpcID: rpcID)
        if let early = finishedHandshakeResults.removeValue(forKey: key) {
            continuation.resume(with: early)
            return
        }

        guard var current = incarnation,
              current.id == incarnationID,
              case .handshaking(var hs) = current.phase,
              hs.expectedRPCID == rpcID else {
            continuation.resume(throwing: MatchTransportError.unavailable)
            return
        }

        if let buffered = hs.bufferedResult {
            hs.bufferedResult = nil
            hs.resolved = true
            hs.watchdogTask?.cancel()
            hs.watchdogTask = nil
            current.phase = .handshaking(hs)
            incarnation = current
            finishedHandshakeResults.removeValue(forKey: key)
            continuation.resume(with: buffered)
            return
        }

        hs.continuation = continuation
        current.phase = .handshaking(hs)
        incarnation = current
    }

    private func resolveHandshake(
        incarnationID: UInt64,
        rpcID: ACPRPCID,
        with result: Result<ACPJSONValue, Error>
    ) {
        let key = HandshakeResultKey(incarnationID: incarnationID, rpcID: rpcID)
        guard var current = incarnation,
              current.id == incarnationID,
              case .handshaking(var hs) = current.phase,
              hs.expectedRPCID == rpcID else {
            return
        }

        hs.watchdogTask?.cancel()
        hs.watchdogTask = nil

        if let continuation = hs.continuation {
            hs.continuation = nil
            hs.resolved = true
            current.phase = .handshaking(hs)
            incarnation = current
            finishedHandshakeResults.removeValue(forKey: key)
            continuation.resume(with: result)
        } else if !hs.resolved && hs.bufferedResult == nil {
            hs.bufferedResult = result
            current.phase = .handshaking(hs)
            incarnation = current
            finishedHandshakeResults[key] = result
        }
    }

    private func handleHandshakeTimeout(incarnationID: UInt64, rpcID: ACPRPCID) {
        resolveHandshake(incarnationID: incarnationID, rpcID: rpcID, with: .failure(MatchTransportError.processFailed))
    }

    private func handleHandshakeWriteFailure(incarnationID: UInt64, rpcID: ACPRPCID) {
        resolveHandshake(incarnationID: incarnationID, rpcID: rpcID, with: .failure(MatchTransportError.processFailed))
    }

    // MARK: - Turn waiting and cancellation

    private func awaitTurnResult(token: ACPGenerationToken) async throws -> MatchSelection {
        if Task.isCancelled {
            finishedTurnResults.removeValue(forKey: token)
            cancelTurn(token: token)
            throw CancellationError()
        }
        return try await withCheckedThrowingContinuation { continuation in
            attachTurnWaiter(continuation, for: token)
        }
    }

    private func attachTurnWaiter(
        _ continuation: CheckedContinuation<MatchSelection, Error>,
        for token: ACPGenerationToken
    ) {
        if let finished = finishedTurnResults.removeValue(forKey: token) {
            continuation.resume(with: finished)
            return
        }

        guard var current = incarnation,
              current.id == token.incarnation,
              case .busy(let sessionID, var turn) = current.phase,
              turn.token == token else {
            let fallbackError: Error = Task.isCancelled ? CancellationError() : MatchTransportError.processFailed
            continuation.resume(throwing: fallbackError)
            return
        }

        turn.continuation = continuation
        current.phase = .busy(sessionID: sessionID, turn: turn)
        incarnation = current
    }

    private func cancelTurn(token: ACPGenerationToken) {
        guard var current = incarnation,
              current.id == token.incarnation,
              case .busy(let sessionID, var turn) = current.phase,
              turn.token == token else {
            return
        }

        let continuation = turn.continuation
        turn.continuation = nil
        turn.reducer.beginCancellation()

        let watchdog = Task { [sleep = self.sleep, timeout = self.configuration.cancelDrainTimeoutNanoseconds] in
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            await self.handleCancelDrainTimeout(token: token)
        }

        current.phase = .drainingCancel(
            sessionID: sessionID,
            turn: DrainingTurn(
                token: token,
                reducer: turn.reducer,
                watchdogTask: watchdog
            )
        )
        incarnation = current

        if let continuation {
            continuation.resume(throwing: CancellationError())
        } else {
            finishedTurnResults[token] = .failure(CancellationError())
        }

        let child = current.child
        Task {
            do {
                let cancelData = try ACPFrameEncoder.encodeSessionCancel(sessionID: sessionID)
                try await child.write(cancelData)
            } catch {
                await self.handleCancelWriteFailure(token: token)
            }
        }
    }

    private func handleCancelDrainTimeout(token: ACPGenerationToken) {
        guard let current = incarnation,
              current.id == token.incarnation,
              case .drainingCancel(_, let draining) = current.phase,
              draining.token == token else {
            return
        }
        retireIncarnation(expectedID: token.incarnation, newStatus: .error(.processFailed), scheduleRecovery: true)
    }

    private func handleCancelWriteFailure(token: ACPGenerationToken) {
        guard let current = incarnation,
              current.id == token.incarnation,
              case .drainingCancel(_, let draining) = current.phase,
              draining.token == token else {
            return
        }
        retireIncarnation(expectedID: token.incarnation, newStatus: .error(.processFailed), scheduleRecovery: true)
    }

    private func handleTurnWriteFailure(token: ACPGenerationToken) {
        guard let current = incarnation,
              current.id == token.incarnation,
              case .busy(_, let turn) = current.phase,
              turn.token == token else {
            return
        }
        retireIncarnation(
            expectedID: token.incarnation,
            newStatus: .error(.processFailed),
            waiterError: MatchTransportError.processFailed,
            scheduleRecovery: true
        )
    }

    private func resolveActiveTurn(
        _ turn: inout ActiveTurn,
        with result: Result<MatchSelection, Error>
    ) {
        if let continuation = turn.continuation {
            turn.continuation = nil
            continuation.resume(with: result)
        } else {
            finishedTurnResults[turn.token] = result
        }
    }

    // MARK: - Child event handling

    private func handleChildEvent(_ event: ACPChildEvent, incarnationID: UInt64) {
        guard var current = incarnation, current.id == incarnationID else {
            return
        }

        switch event {
        case .stdout(let data):
            let frames: [ACPFrame]
            do {
                frames = try current.decoder.append(data)
            } catch {
                incarnation = current
                retireIncarnation(
                    expectedID: incarnationID,
                    newStatus: .error(.protocolFailure),
                    waiterError: MatchTransportError.protocolFailure,
                    scheduleRecovery: true
                )
                return
            }
            incarnation = current

            for frame in frames {
                guard incarnation?.id == incarnationID else {
                    return
                }
                handleFrame(frame, incarnationID: incarnationID)
            }

        case .exited:
            _ = try? current.decoder.finish()
            incarnation = current
            retireIncarnation(
                expectedID: incarnationID,
                newStatus: .error(.processFailed),
                waiterError: MatchTransportError.processFailed,
                scheduleRecovery: true
            )
        }
    }

    private func handleChildStreamEnded(incarnationID: UInt64) {
        guard incarnation?.id == incarnationID else {
            return
        }
        retireIncarnation(
            expectedID: incarnationID,
            newStatus: .error(.processFailed),
            waiterError: MatchTransportError.processFailed,
            scheduleRecovery: true
        )
    }

    private func handleFrame(_ frame: ACPFrame, incarnationID: UInt64) {
        guard var current = incarnation, current.id == incarnationID else {
            return
        }

        switch current.phase {
        case .handshaking(let hs):
            switch frame {
            case .request(let requestID, let method, _):
                let reply: ACPWireReply = method == "session/request_permission"
                    ? .denyPermission(id: requestID)
                    : .rejectMethod(id: requestID)
                sendWireReply(reply, on: current.child)
                resolveHandshake(
                    incarnationID: incarnationID,
                    rpcID: hs.expectedRPCID,
                    with: .failure(MatchTransportError.protocolFailure)
                )

            case .notification:
                break

            case .response(let id, let result):
                if id == hs.expectedRPCID {
                    resolveHandshake(incarnationID: incarnationID, rpcID: id, with: .success(result))
                }

            case .errorResponse(let id, let rpcError):
                if id == nil || id == hs.expectedRPCID {
                    resolveHandshake(
                        incarnationID: incarnationID,
                        rpcID: hs.expectedRPCID,
                        with: .failure(HandshakeRPCFailure(error: rpcError))
                    )
                }
            }

        case .ready:
            if case .request(let requestID, let method, _) = frame {
                let reply: ACPWireReply = method == "session/request_permission"
                    ? .denyPermission(id: requestID)
                    : .rejectMethod(id: requestID)
                sendWireReply(reply, on: current.child)
                retireIncarnation(
                    expectedID: incarnationID,
                    newStatus: .error(.protocolFailure),
                    scheduleRecovery: true
                )
            }

        case .busy(let sessionID, var turn):
            let step = turn.reducer.receive(frame, generation: turn.token)
            if let reply = step.reply {
                sendWireReply(reply, on: current.child)
            }

            switch step.outcome {
            case .ignored, .appendedText:
                current.phase = .busy(sessionID: sessionID, turn: turn)
                incarnation = current

            case .completed(let selection):
                current.phase = .ready(sessionID: sessionID)
                incarnation = current
                resolveActiveTurn(&turn, with: .success(selection))

            case .cancelled:
                // Unexpected server-side cancellation while turn was not locally cancelled.
                current.phase = .ready(sessionID: sessionID)
                incarnation = current
                resolveActiveTurn(&turn, with: .failure(MatchTransportError.protocolFailure))

            case .failed(let failure):
                switch failure {
                case .responseValidation(let responseError):
                    // Wire turn finished cleanly; propagate MatchResponseError unchanged and keep session ready.
                    current.phase = .ready(sessionID: sessionID)
                    incarnation = current
                    resolveActiveTurn(&turn, with: .failure(responseError))

                case .unexpectedStopReason, .invalidTerminalResult:
                    current.phase = .ready(sessionID: sessionID)
                    incarnation = current
                    resolveActiveTurn(&turn, with: .failure(MatchTransportError.protocolFailure))

                case .rpcError(let category):
                    switch category {
                    case .loggedOut:
                        retireIncarnation(
                            expectedID: incarnationID,
                            newStatus: .loggedOut,
                            waiterError: MatchTransportError.unavailable,
                            scheduleRecovery: false
                        )
                    case .offline:
                        retireIncarnation(
                            expectedID: incarnationID,
                            newStatus: .offline,
                            waiterError: MatchTransportError.offline,
                            scheduleRecovery: true
                        )
                    case .quotaExceeded:
                        retireIncarnation(
                            expectedID: incarnationID,
                            newStatus: .quota,
                            waiterError: MatchTransportError.quotaExceeded,
                            scheduleRecovery: false
                        )
                    case .cancelled, .protocolFailure:
                        current.phase = .ready(sessionID: sessionID)
                        incarnation = current
                        resolveActiveTurn(&turn, with: .failure(MatchTransportError.protocolFailure))
                    }

                case .responseTooLarge, .toolOrPermissionRejected:
                    // Turn is still in-flight on the wire; retire incarnation rather than reusing an ambiguous stream.
                    retireIncarnation(
                        expectedID: incarnationID,
                        newStatus: .error(.protocolFailure),
                        waiterError: MatchTransportError.protocolFailure,
                        scheduleRecovery: true
                    )
                }
            }

        case .drainingCancel(let sessionID, var draining):
            let step = draining.reducer.receive(frame, generation: draining.token)
            if let reply = step.reply {
                sendWireReply(reply, on: current.child)
            }

            switch step.outcome {
            case .cancelled:
                draining.watchdogTask?.cancel()
                draining.watchdogTask = nil
                current.phase = .ready(sessionID: sessionID)
                incarnation = current
            default:
                current.phase = .drainingCancel(sessionID: sessionID, turn: draining)
                incarnation = current
            }
        }
    }

    private func sendWireReply(_ reply: ACPWireReply, on child: any ACPChildProcess) {
        let encoded: Data?
        switch reply {
        case .denyPermission(let id):
            encoded = try? ACPFrameEncoder.encodePermissionDenied(id: id)
        case .rejectMethod(let id):
            encoded = try? ACPFrameEncoder.encodeMethodNotSupportedError(id: id)
        }
        guard let encoded else { return }
        Task {
            try? await child.write(encoded)
        }
    }

    // MARK: - Retirement and bounded backoff recovery

    private func retireIncarnation(
        expectedID: UInt64,
        newStatus: ACPStatus,
        waiterError: Error = MatchTransportError.processFailed,
        scheduleRecovery shouldRecover: Bool
    ) {
        guard let current = incarnation, current.id == expectedID else {
            return
        }
        let commandGeneration = current.commandGeneration
        let cliPath = desiredCLIPath

        let oldChild = detachIncarnation(failingWaitersWith: waiterError)
        if let oldChild {
            Task { await oldChild.terminate() }
        }

        if latestCommandGeneration == commandGeneration && status != .stopped {
            setStatus(newStatus)
            if shouldRecover {
                scheduleRecovery(for: commandGeneration, cliPath: cliPath)
            }
        }
    }

    private func detachIncarnation(failingWaitersWith error: Error) -> (any ACPChildProcess)? {
        guard let existing = incarnation else {
            return nil
        }
        incarnation = nil
        existing.readerTask?.cancel()

        switch existing.phase {
        case .handshaking(let hs):
            hs.watchdogTask?.cancel()
            let key = HandshakeResultKey(incarnationID: existing.id, rpcID: hs.expectedRPCID)
            if let continuation = hs.continuation {
                continuation.resume(throwing: error)
            } else if !hs.resolved && hs.bufferedResult == nil {
                finishedHandshakeResults[key] = .failure(error)
            }
        case .busy(_, var turn):
            resolveActiveTurn(&turn, with: .failure(error))
        case .drainingCancel(_, let draining):
            draining.watchdogTask?.cancel()
        case .ready:
            break
        }

        return existing.child
    }

    private func scheduleRecovery(for commandGeneration: UInt64, cliPath: String?) {
        guard latestCommandGeneration == commandGeneration, status != .stopped else {
            return
        }
        guard consecutiveRecoveryFailures < configuration.maxConsecutiveRecoveryFailures else {
            return
        }

        let delay: UInt64
        if configuration.backoffNanoseconds.isEmpty {
            delay = 0
        } else {
            let index = min(consecutiveRecoveryFailures, configuration.backoffNanoseconds.count - 1)
            delay = configuration.backoffNanoseconds[index]
        }
        consecutiveRecoveryFailures += 1

        recoveryTask?.cancel()
        recoveryTask = Task { [sleep = self.sleep] in
            do {
                if delay > 0 {
                    try await sleep(delay)
                }
            } catch {
                return
            }
            await self.runRecovery(commandGeneration: commandGeneration, cliPath: cliPath)
        }
    }

    private func runRecovery(commandGeneration: UInt64, cliPath: String?) async {
        guard latestCommandGeneration == commandGeneration,
              status != .stopped,
              incarnation == nil else {
            return
        }
        setStatus(.starting)
        await startIncarnation(commandGeneration: commandGeneration, cliPath: cliPath)
    }

    // MARK: - Helpers

    private func cancelBackgroundTasks() {
        startupTask?.cancel()
        startupTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    private func isNewerGeneration(_ generation: UInt64) -> Bool {
        guard let latest = latestCommandGeneration else {
            return true
        }
        return generation > latest
    }

    private func isCurrentIncarnation(_ incarnationID: UInt64, commandGeneration: UInt64) -> Bool {
        incarnation?.id == incarnationID && latestCommandGeneration == commandGeneration
    }

    private func replaceStatusStream() -> AsyncStream<ACPStatus> {
        statusContinuation?.finish()
        let (stream, continuation) = AsyncStream<ACPStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        statusContinuation = continuation
        return stream
    }

    private func makeFinishedStream() -> AsyncStream<ACPStatus> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }

    private func setStatus(_ newStatus: ACPStatus) {
        guard status != newStatus else {
            return
        }
        status = newStatus
        statusContinuation?.yield(newStatus)
    }

    private func transportErrorForUnavailableState() -> MatchTransportError {
        switch status {
        case .stopped, .starting, .ready, .missingCLI, .loggedOut:
            return .unavailable
        case .offline:
            return .offline
        case .quota:
            return .quotaExceeded
        case .error(let transportError):
            return transportError
        }
    }

    private func nextIncarnationID() -> UInt64 {
        incarnationCounter &+= 1
        return incarnationCounter
    }

    private func nextTurnID() -> UInt64 {
        turnCounter &+= 1
        return turnCounter
    }

    private func nextRPCID() -> Int64 {
        rpcIDCounter += 1
        return rpcIDCounter
    }
}
