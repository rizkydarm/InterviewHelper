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
    /// Atomic write fence covering the full dispatch interval from final guard evaluation
    /// through final stdin write completion.
    private final class WriteGate: @unchecked Sendable {
        private enum State {
            case open
            case writing(priorEpoch: UInt64)
            case dispatched(epoch: UInt64)
            case invalidated(expired: Bool)
        }

        private let lock = NSLock()
        private var state: State = .open
        private let dispatchClock: ACPDispatchClock?
        private let canDispatch: @Sendable () -> Bool

        init(
            dispatchClock: ACPDispatchClock? = nil,
            canDispatch: @escaping @Sendable () -> Bool = { true }
        ) {
            self.dispatchClock = dispatchClock
            self.canDispatch = canDispatch
        }

        /// Marks this write invalidated if it has not yet entered the stdin write path.
        /// Returns `true` iff the write was prevented before dispatch.
        func invalidateIfUnsent() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            switch state {
            case .open:
                state = .invalidated(expired: false)
                return true
            case .writing, .dispatched:
                return false
            case .invalidated:
                return true
            }
        }

        /// Evaluates the final dispatch guard and claims write ownership without yet advancing
        /// the dispatch epoch. Until `markWriteCommitted()` runs after the final stdin write,
        /// stdout remains stamped at `priorEpoch` and is treated as pre-dispatch/ambiguous.
        func tryBeginDispatch() -> Bool {
            lock.lock()
            guard case .open = state else {
                lock.unlock()
                return false
            }
            lock.unlock()

            guard canDispatch() else {
                lock.lock()
                if case .open = state {
                    state = .invalidated(expired: true)
                }
                lock.unlock()
                return false
            }

            lock.lock()
            defer { lock.unlock() }
            guard case .open = state else {
                return false
            }
            let priorEpoch = dispatchClock?.currentEpoch() ?? 0
            state = .writing(priorEpoch: priorEpoch)
            return true
        }

        /// Advances the dispatch epoch once the final byte of the frame has entered child stdin.
        func markWriteCommitted() {
            lock.lock()
            defer { lock.unlock() }
            guard case .writing(let priorEpoch) = state else {
                return
            }
            let epoch = dispatchClock?.advance() ?? (priorEpoch &+ 1)
            state = .dispatched(epoch: epoch)
        }

        /// Atomically checks whether a decoded frame began before this prompt's stdin write
        /// completed. If the prompt has not yet entered the write path, fences the write so
        /// it never reaches child stdin.
        func isFrameBeforeDispatch(frameStartEpoch: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            switch state {
            case .open:
                state = .invalidated(expired: false)
                return true
            case .writing(let priorEpoch):
                return frameStartEpoch <= priorEpoch
            case .dispatched(let dispatchEpoch):
                return frameStartEpoch < dispatchEpoch
            case .invalidated:
                return true
            }
        }

        var wasDispatched: Bool {
            lock.lock()
            defer { lock.unlock() }
            switch state {
            case .writing, .dispatched:
                return true
            case .open, .invalidated:
                return false
            }
        }

        var wasExpired: Bool {
            lock.lock()
            defer { lock.unlock() }
            if case .invalidated(let expired) = state {
                return expired
            }
            return false
        }
    }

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

    private enum TurnResult: Sendable {
        case match(MatchSelection)
        case transcript(String)
    }

    private struct ActiveTurn {
        let token: ACPGenerationToken
        let rpcID: ACPRPCID
        var reducer: ACPTurnReducer
        let writeGate: WriteGate
        var continuation: CheckedContinuation<TurnResult, Error>?
    }

    private struct DrainingTurn {
        let token: ACPGenerationToken
        var reducer: ACPTurnReducer
        let cancelWriteGate: WriteGate
        var terminalReceived: Bool = false
        var cancelWriteSettled: Bool = false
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
        let dispatchClock: ACPDispatchClock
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
    private let encodePrompt: @Sendable (ACPRPCID, String, String) async throws -> Data
    private let beforeHandleChildEvent: (@Sendable (ACPChildEvent) async -> Void)?

    private var latestCommandGeneration: UInt64? = nil
    private var desiredCLIPath: String? = nil
    private var status: ACPStatus = .stopped
    private var statusContinuation: AsyncStream<ACPStatus>.Continuation? = nil

    private var incarnationCounter: UInt64 = 0
    private var turnCounter: UInt64 = 0
    private var rpcIDCounter: Int64 = 0
    private var retirementCounter: UInt64 = 0
    private var consecutiveRecoveryFailures: Int = 0

    private var incarnation: Incarnation? = nil
    private var startupTask: Task<Void, Never>? = nil
    private var recoveryTask: Task<Void, Never>? = nil
    private var retiringChildTasks: [UInt64: Task<Void, Never>] = [:]

    private var finishedTurnResults: [ACPGenerationToken: Result<TurnResult, Error>] = [:]
    private var finishedHandshakeResults: [HandshakeResultKey: Result<ACPJSONValue, Error>] = [:]

    var finishedTurnResultCount: Int {
        finishedTurnResults.count
    }

    var activeRetiringChildCount: Int {
        retiringChildTasks.count
    }

    var bufferedDecoderByteCount: Int {
        incarnation?.decoder.bufferedByteCount ?? 0
    }

    init(modelID: String? = nil) {
        self.modelID = modelID
        self.childFactory = LiveACPChildFactory()
        self.configuration = .default
        self.sleep = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
        self.encodePrompt = { id, sessionID, text in
            try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
        }
        self.beforeHandleChildEvent = nil
    }

    private let modelID: String?

    init(
        childFactory: any ACPChildFactory,
        configuration: ACPClientConfiguration = .default,
        modelID: String? = ACPProtocolConstants.requiredModelID,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        encodePrompt: @escaping @Sendable (ACPRPCID, String, String) async throws -> Data = { id, sessionID, text in
            try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
        },
        beforeHandleChildEvent: (@Sendable (ACPChildEvent) async -> Void)? = nil
    ) {
        self.modelID = modelID
        self.childFactory = childFactory
        self.configuration = configuration
        self.sleep = sleep
        self.encodePrompt = encodePrompt
        self.beforeHandleChildEvent = beforeHandleChildEvent
    }

    // MARK: - ACPTransport lifecycle

    func start(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus> {
        guard isNewerGeneration(generation) else {
            return makeFinishedStream()
        }

        latestCommandGeneration = generation
        desiredCLIPath = cliPath
        consecutiveRecoveryFailures = 0
        let stream = replaceStatusStream()

        // Always replace any existing incarnation (including a handshaking one) on a newer start
        // generation so rapid Stop/Start or reversed command delivery never strands a handshake.
        cancelBackgroundTasks()
        let oldChild = detachIncarnation(failingWaitersWith: MatchTransportError.unavailable)
        if let oldChild {
            scheduleChildRetirement(oldChild)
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
            scheduleChildRetirement(oldChild)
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
        let priorStartup = startupTask
        cancelBackgroundTasks()

        let oldChild = detachIncarnation(failingWaitersWith: MatchTransportError.unavailable)
        if let oldChild {
            scheduleChildRetirement(oldChild)
        }

        if status != .stopped {
            status = .stopped
            statusContinuation?.yield(.stopped)
        }
        statusContinuation?.finish()
        statusContinuation = nil

        if let priorStartup {
            await priorStartup.value
        }

        // Await ALL retiring children (not only the most recently attached child).
        while latestCommandGeneration == generation && !retiringChildTasks.isEmpty {
            let pending = Array(retiringChildTasks.values)
            for task in pending {
                await task.value
            }
        }
    }

    // MARK: - MatchTransport

    func match(
        _ request: MatchRequest,
        canDispatch: @escaping @Sendable () -> Bool
    ) async throws -> MatchSelection {
        try Task.checkCancellation()
        guard canDispatch() else { throw MatchTransportError.timeout }

        let validated: ACPValidatedMatchRequest
        do {
            validated = try ACPRequestValidator.validate(request)
        } catch {
            throw MatchTransportError.protocolFailure
        }

        let result = try await runTurn(
            promptText: validated.promptText,
            allowedIDs: validated.allowedIDs,
            canDispatch: canDispatch
        )
        guard case .match(let selection) = result else { throw MatchTransportError.protocolFailure }
        return selection
    }

    func cleanTranscript(prompt: String) async throws -> String {
        let result = try await runTurn(promptText: prompt, allowedIDs: nil, canDispatch: { true })
        guard case .transcript(let cleaned) = result else { throw MatchTransportError.protocolFailure }
        return cleaned
    }

    private func runTurn(
        promptText: String,
        allowedIDs: Set<NoteID>?,
        canDispatch: @escaping @Sendable () -> Bool
    ) async throws -> TurnResult {
        try Task.checkCancellation()
        guard canDispatch() else { throw MatchTransportError.timeout }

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

        let writeGate = WriteGate(dispatchClock: current.dispatchClock, canDispatch: canDispatch)
        let reducer = ACPTurnReducer(
            generation: token,
            sessionID: sessionID,
            rpcID: rpcID,
            allowedIDs: allowedIDs ?? [],
            maxResponseBytes: allowedIDs == nil ? 64 * 1024 : configuration.maxResponseBytes,
            acceptsTranscript: allowedIDs == nil
        )

        current.phase = .busy(
            sessionID: sessionID,
            turn: ActiveTurn(
                token: token,
                rpcID: rpcID,
                reducer: reducer,
                writeGate: writeGate,
                continuation: nil
            )
        )
        incarnation = current
        let child = current.child

        return try await withTaskCancellationHandler {
            try await self.executeBusyTurn(
                token: token,
                rpcID: rpcID,
                sessionID: sessionID,
                promptText: promptText,
                child: child,
                writeGate: writeGate,
                canDispatch: canDispatch
            )
        } onCancel: {
            _ = writeGate.invalidateIfUnsent()
            Task {
                await self.cancelTurn(token: token)
            }
        }
    }

    private func executeBusyTurn(
        token: ACPGenerationToken,
        rpcID: ACPRPCID,
        sessionID: String,
        promptText: String,
        child: any ACPChildProcess,
        writeGate: WriteGate,
        canDispatch: @escaping @Sendable () -> Bool
    ) async throws -> TurnResult {
        if Task.isCancelled {
            _ = writeGate.invalidateIfUnsent()
            cancelTurn(token: token, waiterAlreadyCancelled: true)
            finishedTurnResults.removeValue(forKey: token)
            throw CancellationError()
        }
        if !canDispatch() {
            _ = writeGate.invalidateIfUnsent()
            failUnsentActiveTurn(token: token)
            finishedTurnResults.removeValue(forKey: token)
            throw MatchTransportError.timeout
        }

        let payload: Data
        do {
            payload = try await encodePrompt(rpcID, sessionID, promptText)
            guard payload.count <= configuration.maxFrameBytes else {
                throw MatchTransportError.protocolFailure
            }
        } catch is CancellationError {
            _ = writeGate.invalidateIfUnsent()
            cancelTurn(token: token, waiterAlreadyCancelled: true)
            finishedTurnResults.removeValue(forKey: token)
            throw CancellationError()
        } catch {
            _ = writeGate.invalidateIfUnsent()
            failUnsentActiveTurn(token: token)
            finishedTurnResults.removeValue(forKey: token)
            throw MatchTransportError.protocolFailure
        }

        if Task.isCancelled {
            _ = writeGate.invalidateIfUnsent()
            cancelTurn(token: token, waiterAlreadyCancelled: true)
            finishedTurnResults.removeValue(forKey: token)
            throw CancellationError()
        }

        guard isTurnStillBusy(token: token) else {
            _ = writeGate.invalidateIfUnsent()
            let finished = finishedTurnResults.removeValue(forKey: token)
            if Task.isCancelled {
                throw CancellationError()
            }
            if let finished {
                return try finished.get()
            }
            throw MatchTransportError.unavailable
        }

        if !canDispatch() {
            _ = writeGate.invalidateIfUnsent()
            failUnsentActiveTurn(token: token)
            finishedTurnResults.removeValue(forKey: token)
            throw MatchTransportError.timeout
        }

        Task {
            do {
                try await child.write(
                    payload,
                    shouldSend: {
                        writeGate.tryBeginDispatch()
                    },
                    onCommit: {
                        writeGate.markWriteCommitted()
                    }
                )
            } catch is CancellationError {
                // Prompt write was fenced before reaching child stdin (cancellation or coordinator expiry).
                await self.handleTurnWriteFenced(token: token)
                return
            } catch {
                await self.handleTurnWriteFailure(token: token)
            }
        }
        return try await awaitTurnResult(token: token)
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
            scheduleChildRetirement(spawned.child)
            return
        }

        let incarnationID = nextIncarnationID()
        let initialHandshake = HandshakeState(
            expectedRPCID: .int(0),
            continuation: nil,
            bufferedResult: nil,
            watchdogTask: nil
        )
        let dispatchClock = spawned.child.dispatchClock ?? ACPDispatchClock()
        var newIncarnation = Incarnation(
            id: incarnationID,
            commandGeneration: commandGeneration,
            child: spawned.child,
            dispatchClock: dispatchClock,
            decoder: ACPFrameDecoder(maxFrameBytes: configuration.maxFrameBytes),
            readerTask: nil,
            phase: .handshaking(initialHandshake)
        )

        let child = spawned.child
        let beforeEvent = self.beforeHandleChildEvent
        newIncarnation.readerTask = Task {
            for await event in child.events {
                if Task.isCancelled { break }
                if let beforeEvent {
                    await beforeEvent(event)
                }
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

            let selectedModelID = modelID ?? AgyEffort.saved.modelID
            let setModelID = ACPRPCID.int(nextRPCID())
            let setModelPayload = try ACPFrameEncoder.encodeSessionSetModel(
                id: setModelID,
                sessionID: sessionID,
                modelID: selectedModelID
            )
            let setModelResult = try await performHandshakeRPC(
                incarnationID: incarnationID,
                rpcID: setModelID,
                payload: setModelPayload,
                child: child
            )
            try ACPHandshakeParser.validateSetModelResult(
                setModelResult,
                expectedModelID: selectedModelID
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

    private func isTurnStillBusy(token: ACPGenerationToken) -> Bool {
        guard let current = incarnation,
              current.id == token.incarnation,
              case .busy(_, let turn) = current.phase,
              turn.token == token else {
            return false
        }
        return true
    }

    private func failUnsentActiveTurn(token: ACPGenerationToken) {
        guard var current = incarnation,
              current.id == token.incarnation,
              case .busy(let sessionID, let turn) = current.phase,
              turn.token == token else {
            return
        }
        current.phase = .ready(sessionID: sessionID)
        incarnation = current
    }

    private func awaitTurnResult(token: ACPGenerationToken) async throws -> TurnResult {
        if Task.isCancelled {
            cancelTurn(token: token, waiterAlreadyCancelled: true)
            finishedTurnResults.removeValue(forKey: token)
            throw CancellationError()
        }
        defer {
            finishedTurnResults.removeValue(forKey: token)
        }
        return try await withCheckedThrowingContinuation { continuation in
            attachTurnWaiter(continuation, for: token)
        }
    }

    private func attachTurnWaiter(
        _ continuation: CheckedContinuation<TurnResult, Error>,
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

    private func cancelTurn(token: ACPGenerationToken, waiterAlreadyCancelled: Bool = false) {
        guard var current = incarnation,
              current.id == token.incarnation,
              case .busy(let sessionID, var turn) = current.phase,
              turn.token == token else {
            return
        }

        let continuation = turn.continuation
        turn.continuation = nil

        // If the prompt was fenced before reaching child stdin, nothing was sent on the wire:
        // skip session/cancel and immediately restore the session to .ready.
        if turn.writeGate.invalidateIfUnsent() {
            current.phase = .ready(sessionID: sessionID)
            incarnation = current
            if let continuation {
                continuation.resume(throwing: CancellationError())
            } else if !waiterAlreadyCancelled {
                finishedTurnResults[token] = .failure(CancellationError())
            }
            return
        }

        turn.reducer.beginCancellation()

        let cancelWriteGate = WriteGate()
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
                cancelWriteGate: cancelWriteGate,
                terminalReceived: false,
                cancelWriteSettled: false,
                watchdogTask: watchdog
            )
        )
        incarnation = current

        if let continuation {
            continuation.resume(throwing: CancellationError())
        } else if !waiterAlreadyCancelled {
            finishedTurnResults[token] = .failure(CancellationError())
        }

        let child = current.child
        Task {
            do {
                let cancelData = try ACPFrameEncoder.encodeSessionCancel(sessionID: sessionID)
                try await child.write(
                    cancelData,
                    shouldSend: {
                        cancelWriteGate.tryBeginDispatch()
                    },
                    onCommit: {
                        cancelWriteGate.markWriteCommitted()
                    }
                )
                await self.handleCancelWriteSettled(token: token)
            } catch is CancellationError {
                await self.handleCancelWriteSettled(token: token)
            } catch {
                await self.handleCancelWriteFailure(token: token)
            }
        }
    }

    private func handleCancelWriteSettled(token: ACPGenerationToken) {
        guard var current = incarnation,
              current.id == token.incarnation,
              case .drainingCancel(let sessionID, var draining) = current.phase,
              draining.token == token else {
            return
        }
        draining.cancelWriteSettled = true
        if draining.terminalReceived {
            draining.watchdogTask?.cancel()
            draining.watchdogTask = nil
            current.phase = .ready(sessionID: sessionID)
            incarnation = current
        } else {
            current.phase = .drainingCancel(sessionID: sessionID, turn: draining)
            incarnation = current
        }
    }

    private func handleCancelDrainTimeout(token: ACPGenerationToken) {
        guard let current = incarnation,
              current.id == token.incarnation,
              case .drainingCancel(_, let draining) = current.phase,
              draining.token == token else {
            return
        }
        _ = draining.cancelWriteGate.invalidateIfUnsent()
        retireIncarnation(expectedID: token.incarnation, newStatus: .error(.processFailed), scheduleRecovery: true)
    }

    private func handleCancelWriteFailure(token: ACPGenerationToken) {
        guard let current = incarnation,
              current.id == token.incarnation,
              case .drainingCancel(_, let draining) = current.phase,
              draining.token == token else {
            return
        }
        _ = draining.cancelWriteGate.invalidateIfUnsent()
        retireIncarnation(expectedID: token.incarnation, newStatus: .error(.processFailed), scheduleRecovery: true)
    }

    private func handleTurnWriteFenced(token: ACPGenerationToken) {
        guard var current = incarnation,
              current.id == token.incarnation,
              case .busy(let sessionID, var turn) = current.phase,
              turn.token == token else {
            return
        }
        guard !turn.writeGate.wasDispatched else {
            return
        }
        current.phase = .ready(sessionID: sessionID)
        incarnation = current
        let error: Error = turn.writeGate.wasExpired ? MatchTransportError.timeout : CancellationError()
        resolveActiveTurn(&turn, with: .failure(error))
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
        with result: Result<TurnResult, Error>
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
        case .stdout(let data, let captureEpoch):
            let arrivalEpoch = captureEpoch ?? current.dispatchClock.currentEpoch()
            let decodedFrames: [ACPDecodedFrame]
            do {
                decodedFrames = try current.decoder.append(data, arrivalTag: arrivalEpoch)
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

            for decoded in decodedFrames {
                guard incarnation?.id == incarnationID else {
                    return
                }
                handleFrame(decoded, incarnationID: incarnationID)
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

    private func handleFrame(_ decoded: ACPDecodedFrame, incarnationID: UInt64) {
        guard var current = incarnation, current.id == incarnationID else {
            return
        }
        let frame = decoded.frame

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

        case .ready(let sessionID):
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
            } else if Self.isAmbiguousUnsolicitedOutput(frame, sessionID: sessionID, activeRPCID: nil) {
                retireIncarnation(
                    expectedID: incarnationID,
                    newStatus: .error(.protocolFailure),
                    scheduleRecovery: true
                )
            }

        case .busy(let sessionID, var turn):
            // An uncorrelated error response makes the active stream state ambiguous; retire incarnation.
            if case .errorResponse(let id, let rpcError) = frame, id == nil {
                let category = ACPHandshakeParser.classifyError(rpcError)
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
                    retireIncarnation(
                        expectedID: incarnationID,
                        newStatus: .error(.protocolFailure),
                        waiterError: MatchTransportError.protocolFailure,
                        scheduleRecovery: true
                    )
                }
                return
            }

            // Reject ambiguous untagged output (or response claiming this turn's RPC ID) whose frame began
            // before B's prompt actually dispatched to child stdin, fencing any unsent write and retiring the child.
            if Self.isAmbiguousUnsolicitedOutput(frame, sessionID: sessionID, activeRPCID: turn.rpcID),
               turn.writeGate.isFrameBeforeDispatch(frameStartEpoch: decoded.startTag)
            {
                retireIncarnation(
                    expectedID: incarnationID,
                    newStatus: .error(.protocolFailure),
                    waiterError: MatchTransportError.protocolFailure,
                    scheduleRecovery: true
                )
                return
            }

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
                resolveActiveTurn(&turn, with: .success(.match(selection)))

            case .completedTranscript(let transcript):
                current.phase = .ready(sessionID: sessionID)
                incarnation = current
                resolveActiveTurn(&turn, with: .success(.transcript(transcript)))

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

                case .responseTooLarge, .toolOrPermissionRejected, .malformedNotification:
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
            // An uncorrelated error during cancel drain leaves the stream ambiguous:
            // never reopen the session on an uncorrelated frame; retire this incarnation.
            if case .errorResponse(let id, _) = frame, id == nil {
                _ = draining.cancelWriteGate.invalidateIfUnsent()
                draining.watchdogTask?.cancel()
                retireIncarnation(
                    expectedID: incarnationID,
                    newStatus: .error(.protocolFailure),
                    scheduleRecovery: true
                )
                return
            }

            let step = draining.reducer.receive(frame, generation: draining.token)
            if let reply = step.reply {
                sendWireReply(reply, on: current.child)
            }

            switch step.outcome {
            case .cancelled:
                draining.terminalReceived = true
                // Fence session/cancel if it has not yet reached stdin.
                if draining.cancelWriteGate.invalidateIfUnsent() {
                    draining.cancelWriteSettled = true
                }
                if draining.cancelWriteSettled {
                    draining.watchdogTask?.cancel()
                    draining.watchdogTask = nil
                    current.phase = .ready(sessionID: sessionID)
                    incarnation = current
                } else {
                    // Cancel write is already in flight on stdin: hold session quarantined
                    // until the write settles so a late session/cancel can never hit the next turn.
                    current.phase = .drainingCancel(sessionID: sessionID, turn: draining)
                    incarnation = current
                }
            default:
                current.phase = .drainingCancel(sessionID: sessionID, turn: draining)
                incarnation = current
            }
        }
    }

    private static func parseRPCID(from value: ACPJSONValue) -> ACPRPCID? {
        switch value {
        case .int(let intValue):
            return .int(intValue)
        case .string(let stringValue):
            return .string(stringValue)
        default:
            return nil
        }
    }

    /// Detects output that is ambiguous when no prompt has been dispatched yet (`.ready` or pre-dispatch `.busy`).
    private static func isAmbiguousUnsolicitedOutput(
        _ frame: ACPFrame,
        sessionID: String,
        activeRPCID: ACPRPCID?
    ) -> Bool {
        switch frame {
        case .response(let id, _):
            return activeRPCID != nil && id == activeRPCID

        case .errorResponse(let id, _):
            return activeRPCID != nil && id == activeRPCID

        case .notification(let method, let params):
            guard method == "session/update",
                  let paramsDict = params?.objectValue else {
                return false
            }

            if let sessionIDValue = paramsDict["sessionId"] {
                guard let incomingSessionID = sessionIDValue.stringValue else {
                    return true
                }
                guard incomingSessionID == sessionID else {
                    return false
                }
            }

            if let taggedRPCIDValue = paramsDict["rpcId"] ?? paramsDict["requestId"] {
                guard let taggedRPCID = parseRPCID(from: taggedRPCIDValue) else {
                    return true
                }
                // Explicitly tagged for an earlier/other turn -> not ambiguous for this turn.
                guard let activeRPCID, taggedRPCID == activeRPCID else {
                    return false
                }
                return true
            }

            guard let updateDict = paramsDict["update"]?.objectValue,
                  let updateKind = updateDict["sessionUpdate"]?.stringValue else {
                return false
            }

            switch updateKind {
            case "agent_message_chunk", "tool_call", "tool_call_update":
                return true
            default:
                return false
            }

        case .request:
            return false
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
            scheduleChildRetirement(oldChild)
        }

        if latestCommandGeneration == commandGeneration && status != .stopped {
            setStatus(newStatus)
            if shouldRecover {
                scheduleRecovery(for: commandGeneration, cliPath: cliPath)
            }
        }
    }

    private func scheduleChildRetirement(_ child: any ACPChildProcess) {
        retirementCounter &+= 1
        let retirementID = retirementCounter
        let task = Task { [weak self] in
            await child.terminate()
            await self?.clearRetiringChildTask(id: retirementID)
        }
        retiringChildTasks[retirementID] = task
    }

    private func clearRetiringChildTask(id: UInt64) {
        retiringChildTasks.removeValue(forKey: id)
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
            _ = turn.writeGate.invalidateIfUnsent()
            resolveActiveTurn(&turn, with: .failure(error))
        case .drainingCancel(_, let draining):
            _ = draining.cancelWriteGate.invalidateIfUnsent()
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
