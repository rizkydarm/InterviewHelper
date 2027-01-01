import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import NoteCore
import os
import ScreenCaptureKit

// MARK: - Shared Capture & Clock Abstractions

enum AudioPermissionCheckResult: Sendable, Equatable {
    case granted
    case needsPrompt
    case denied
}

protocol AudioPipelineClock: Sendable {
    var now: ContinuousClock.Instant { get }
}

struct SystemAudioClock: AudioPipelineClock {
    var now: ContinuousClock.Instant { ContinuousClock().now }
}

protocol SystemAudioCaptureSession: Sendable {
    var pcmChunks: AsyncStream<STTPCMChunk> { get }
    var events: AsyncStream<AudioBridgeEvent> { get }
    func stop() async
}

protocol SystemAudioCaptureBackend: Sendable {
    func checkSystemAudioPermission() async -> AudioPermissionCheckResult
    func requestSystemAudioPermission() async -> Bool
    func startCapture(
        generation: UInt64,
        targetFormat: STTPCMFormat
    ) async throws -> any SystemAudioCaptureSession
}

struct STTProviderFallbackInfo: Sendable, Equatable {
    let requestedProvider: STTProviderID
    let activeProvider: STTProviderID
    let reason: String
}

// MARK: - Weak Stop Relay

/// Breaks the session -> proxy -> callback -> session retain cycle by storing only a weak
/// target reference and allowing deterministic detachment on every exit path.
final class CaptureSessionStopRelay<Target: AnyObject & Sendable>: @unchecked Sendable {
    private struct Box: @unchecked Sendable {
        weak var target: Target?
    }

    private let lock = OSAllocatedUnfairLock<Box>(initialState: Box(target: nil))

    func attach(_ target: Target) {
        lock.withLock { $0.target = target }
    }

    func detach() {
        lock.withLock { $0.target = nil }
    }

    func currentTarget() -> Target? {
        lock.withLock { $0.target }
    }
}

// MARK: - SystemAudioService Actor

actor SystemAudioService: InterviewAudioService {
    /// Ordered, finish-once event sink for a single interview generation.
    ///
    /// Concurrency invariant (`@unchecked Sendable`):
    /// - All mutable state (`isFinished`, `lastStatus`, `continuation`) is exclusively
    ///   accessed under `lock`.
    private final class GenerationEventSink: @unchecked Sendable {
        private struct State {
            var isFinished: Bool = false
            var lastStatus: AudioStatus?
            var continuation: AsyncStream<AudioEvent>.Continuation?
        }

        let generation: UInt64
        private let lock: OSAllocatedUnfairLock<State>

        init(generation: UInt64, continuation: AsyncStream<AudioEvent>.Continuation) {
            self.generation = generation
            self.lock = OSAllocatedUnfairLock(
                initialState: State(
                    isFinished: false,
                    lastStatus: nil,
                    continuation: continuation
                )
            )
        }

        var isFinished: Bool {
            lock.withLock { $0.isFinished }
        }

        func emitStatus(_ status: AudioStatus) {
            let continuation: AsyncStream<AudioEvent>.Continuation? = lock.withLock { state in
                guard !state.isFinished else { return nil }
                guard state.lastStatus != status else { return nil }
                state.lastStatus = status
                return state.continuation
            }
            continuation?.yield(.status(status))
        }

        func emitEvent(_ event: AudioEvent) {
            let continuation: AsyncStream<AudioEvent>.Continuation? = lock.withLock { state in
                guard !state.isFinished else { return nil }
                return state.continuation
            }
            continuation?.yield(event)
        }

        func finish(withTerminalStatus status: AudioStatus?) {
            let result: (AsyncStream<AudioEvent>.Continuation?, AudioStatus?) = lock.withLock { state in
                guard !state.isFinished else {
                    return (nil, nil)
                }
                state.isFinished = true
                let cont = state.continuation
                state.continuation = nil
                let statusToEmit: AudioStatus?
                if let status, state.lastStatus != status {
                    state.lastStatus = status
                    statusToEmit = status
                } else {
                    statusToEmit = nil
                }
                return (cont, statusToEmit)
            }

            if let terminalStatus = result.1 {
                result.0?.yield(.status(terminalStatus))
            }
            result.0?.finish()
        }
    }

    private struct ActiveSession {
        let generation: UInt64
        let sink: GenerationEventSink
        var detector: QuestionDetector
        var lastVolatile: TranscriptSegment?
        var sttSession: (any STTSession)?
        var captureSession: (any SystemAudioCaptureSession)?
        var pcmPumpTask: Task<Void, Never>?
        var activityTask: Task<Void, Never>?
        var transcriptTask: Task<Void, Never>?
        var runTask: Task<Void, Never>?
    }

    private static let defaultLocaleIdentifier = "ja-JP"

    private let captureBackend: any SystemAudioCaptureBackend
    private let providerSelector: @Sendable () -> any STTProvider
    private let experimentalProvider: (any STTProvider)?
    private let fallbackProvider: (any STTProvider)?
    private let localeIdentifier: String
    private let detectorConfiguration: QuestionDetector.Configuration
    private let clock: any AudioPipelineClock

    private var highestGeneration: UInt64 = 0
    private var activeSession: ActiveSession?
    private var pendingTeardownTask: Task<Void, Never>?

    private(set) var activeProviderID: STTProviderID?
    private(set) var activeFallbackInfo: STTProviderFallbackInfo?

    init(experimentalProvider: (any STTProvider)? = nil) {
        let appleProvider = AppleSTTProvider()
        self.captureBackend = LiveScreenCaptureBackend()
        self.providerSelector = { appleProvider }
        self.experimentalProvider = experimentalProvider
        self.fallbackProvider = experimentalProvider == nil ? nil : appleProvider
        self.localeIdentifier = Self.defaultLocaleIdentifier
        self.detectorConfiguration = QuestionDetector.Configuration()
        self.clock = SystemAudioClock()
    }

    init(
        captureBackend: any SystemAudioCaptureBackend = LiveScreenCaptureBackend(),
        providerSelector: @escaping @Sendable () -> any STTProvider,
        fallbackProvider: (any STTProvider)? = nil,
        experimentalProvider: (any STTProvider)? = nil,
        localeIdentifier: String = "ja-JP",
        detectorConfiguration: QuestionDetector.Configuration = QuestionDetector.Configuration(),
        clock: any AudioPipelineClock = SystemAudioClock()
    ) {
        self.captureBackend = captureBackend
        self.providerSelector = providerSelector
        self.experimentalProvider = experimentalProvider
        self.fallbackProvider = fallbackProvider
        self.localeIdentifier = localeIdentifier
        self.detectorConfiguration = detectorConfiguration
        self.clock = clock
    }

    init(
        captureBackend: any SystemAudioCaptureBackend = LiveScreenCaptureBackend(),
        provider: any STTProvider,
        fallbackProvider: (any STTProvider)? = nil,
        localeIdentifier: String = "ja-JP",
        detectorConfiguration: QuestionDetector.Configuration = QuestionDetector.Configuration(),
        clock: any AudioPipelineClock = SystemAudioClock()
    ) {
        self.init(
            captureBackend: captureBackend,
            providerSelector: { provider },
            fallbackProvider: fallbackProvider,
            localeIdentifier: localeIdentifier,
            detectorConfiguration: detectorConfiguration,
            clock: clock
        )
    }

    func start(generation: UInt64) -> AsyncStream<AudioEvent> {
        start(generation: generation, provider: .apple)
    }

    func start(generation: UInt64, provider: TranscriptionProviderKind) -> AsyncStream<AudioEvent> {
        guard generation > highestGeneration else {
            return AsyncStream { continuation in
                continuation.finish()
            }
        }
        highestGeneration = generation

        let priorTeardown = retireActiveSession(terminalStatus: .stopped)

        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioEvent.self,
            bufferingPolicy: .unbounded
        )
        let sink = GenerationEventSink(generation: generation, continuation: continuation)

        continuation.onTermination = { [weak self] _ in
            guard !sink.isFinished else { return }
            Task { [weak self] in
                await self?.handleConsumerCancellation(generation: generation)
            }
        }

        sink.emitStatus(.checking)

        var session = ActiveSession(
            generation: generation,
            sink: sink,
            detector: QuestionDetector(configuration: detectorConfiguration),
            lastVolatile: nil,
            sttSession: nil,
            captureSession: nil,
            pcmPumpTask: nil,
            activityTask: nil,
            transcriptTask: nil,
            runTask: nil
        )

        let primaryProvider = (provider == .tinyASR ? experimentalProvider : nil) ?? providerSelector()
        let runTask = Task { [weak self] in
            _ = await self?.runSession(
                generation: generation,
                sink: sink,
                primaryProvider: primaryProvider,
                priorTeardown: priorTeardown
            )
        }
        session.runTask = runTask
        activeSession = session

        return stream
    }

    func stop(generation: UInt64) async {
        guard generation > highestGeneration else {
            return
        }
        highestGeneration = generation

        let teardown = retireActiveSession(terminalStatus: .stopped)
        if let teardown {
            await teardown.value
        }
    }

    // MARK: - Private Lifecycle

    private func isCurrent(generation: UInt64) -> Bool {
        highestGeneration == generation && activeSession?.generation == generation
    }

    @discardableResult
    private func retireActiveSession(terminalStatus: AudioStatus?) -> Task<Void, Never>? {
        let existingTeardown = pendingTeardownTask

        guard var old = activeSession else {
            return existingTeardown
        }
        activeSession = nil
        activeProviderID = nil
        activeFallbackInfo = nil
        old.detector.reset()
        old.lastVolatile = nil
        old.sink.finish(withTerminalStatus: terminalStatus)

        let oldSTT = old.sttSession
        let oldCapture = old.captureSession
        let oldPumpTask = old.pcmPumpTask
        let oldActivityTask = old.activityTask
        let oldTranscriptTask = old.transcriptTask
        let oldRunTask = old.runTask

        oldRunTask?.cancel()
        oldPumpTask?.cancel()
        oldActivityTask?.cancel()
        oldTranscriptTask?.cancel()

        let newTeardown = Task<Void, Never> {
            if let existingTeardown {
                await existingTeardown.value
            }
            if let oldCapture {
                await oldCapture.stop()
            }
            if let oldSTT {
                await oldSTT.cancel()
            }
            if let oldPumpTask {
                await oldPumpTask.value
            }
            if let oldActivityTask {
                await oldActivityTask.value
            }
            if let oldTranscriptTask {
                await oldTranscriptTask.value
            }
            if let oldRunTask {
                await oldRunTask.value
            }
        }
        pendingTeardownTask = newTeardown
        return newTeardown
    }

    private func handleConsumerCancellation(generation: UInt64) async {
        guard isCurrent(generation: generation) else {
            return
        }
        let teardown = retireActiveSession(terminalStatus: nil)
        if let teardown {
            await teardown.value
        }
    }

    private enum SessionFailureOrigin {
        case runLoop
        case pcmPump
        case activity
        case transcript
    }

    private func failCurrentSession(
        generation: UInt64,
        failure: AudioFailure,
        origin: SessionFailureOrigin
    ) async {
        guard var current = activeSession, current.generation == generation else {
            return
        }
        activeSession = nil
        activeProviderID = nil
        activeFallbackInfo = nil
        current.detector.reset()
        current.lastVolatile = nil

        let sttSession = current.sttSession
        let capture = current.captureSession
        let pumpTask = current.pcmPumpTask
        let activityTask = current.activityTask
        let transcriptTask = current.transcriptTask
        let runTask = current.runTask
        let existingTeardown = pendingTeardownTask

        // Cancel sibling tasks only and never await the calling task inside `teardown`
        // (awaiting self from within pcmPump/activity/transcript/runLoop causes a deadlock).
        if origin != .pcmPump { pumpTask?.cancel() }
        if origin != .activity { activityTask?.cancel() }
        if origin != .transcript { transcriptTask?.cancel() }
        if origin != .runLoop { runTask?.cancel() }

        let teardown = Task<Void, Never> {
            if let existingTeardown {
                await existingTeardown.value
            }
            if let capture {
                await capture.stop()
            }
            if let sttSession {
                await sttSession.cancel()
            }
            if origin != .pcmPump, let pumpTask {
                await pumpTask.value
            }
            if origin != .activity, let activityTask {
                await activityTask.value
            }
            if origin != .transcript, let transcriptTask {
                await transcriptTask.value
            }
            if origin != .runLoop, let runTask {
                await runTask.value
            }
        }

        let callerTask: Task<Void, Never>?
        switch origin {
        case .runLoop:
            callerTask = runTask
        case .pcmPump:
            callerTask = pumpTask
        case .activity:
            callerTask = activityTask
        case .transcript:
            callerTask = transcriptTask
        }

        // Subsequent start()/stop() calls wait on `fullDrain`, ensuring the calling task
        // finishes unwinding and drops its session references once `failCurrentSession` returns.
        let fullDrain = Task<Void, Never> {
            await teardown.value
            if let callerTask {
                await callerTask.value
            }
        }
        pendingTeardownTask = fullDrain
        await teardown.value

        // Emit terminal failure and finish stream only after capture and decoder teardown completes.
        current.sink.finish(withTerminalStatus: .failed(failure))
    }

    private func runSession(
        generation: UInt64,
        sink: GenerationEventSink,
        primaryProvider: any STTProvider,
        priorTeardown: Task<Void, Never>?
    ) async {
        if let priorTeardown {
            await priorTeardown.value
        }
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return
        }

        // 1. System audio permission (shared ScreenCaptureKit boundary; blocks all providers on denial).
        let systemPermission = await captureBackend.checkSystemAudioPermission()
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return
        }
        switch systemPermission {
        case .granted:
            break
        case .denied:
            sink.emitStatus(.needsPermission(.systemAudio))
            await failCurrentSession(generation: generation, failure: .denied(.systemAudio), origin: .runLoop)
            return
        case .needsPrompt:
            sink.emitStatus(.needsPermission(.systemAudio))
            let granted = await captureBackend.requestSystemAudioPermission()
            guard isCurrent(generation: generation), !Task.isCancelled else {
                return
            }
            guard granted else {
                await failCurrentSession(generation: generation, failure: .denied(.systemAudio), origin: .runLoop)
                return
            }
            sink.emitStatus(.checking)
        }

        // 2. Resolve STT provider readiness and create a fresh generation-scoped STTSession.
        let preparedSession: (session: any STTSession, fallbackInfo: STTProviderFallbackInfo?)
        do {
            preparedSession = try await prepareSTTSession(
                generation: generation,
                primaryProvider: primaryProvider,
                sink: sink
            )
        } catch is CancellationError {
            if isCurrent(generation: generation), !Task.isCancelled {
                await failCurrentSession(generation: generation, failure: .assets, origin: .runLoop)
            }
            return
        } catch let failure as AudioFailure {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: failure, origin: .runLoop)
            }
            return
        } catch {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: Self.mapProviderError(error), origin: .runLoop)
            }
            return
        }

        let sttSession = preparedSession.session
        guard isCurrent(generation: generation), !Task.isCancelled else {
            await sttSession.cancel()
            return
        }

        activeSession?.sttSession = sttSession
        activeProviderID = sttSession.providerID
        activeFallbackInfo = preparedSession.fallbackInfo

        // 3. Start shared audio-only ScreenCaptureKit pipeline targeting the provider's PCM format.
        let captureSession: any SystemAudioCaptureSession
        do {
            captureSession = try await captureBackend.startCapture(
                generation: generation,
                targetFormat: sttSession.requiredPCMFormat
            )
        } catch is CancellationError {
            if isCurrent(generation: generation), !Task.isCancelled {
                await failCurrentSession(generation: generation, failure: .capture, origin: .runLoop)
            }
            return
        } catch let failure as AudioFailure {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: failure, origin: .runLoop)
            }
            return
        } catch {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: .capture, origin: .runLoop)
            }
            return
        }

        guard isCurrent(generation: generation), !Task.isCancelled else {
            await captureSession.stop()
            await sttSession.cancel()
            return
        }

        activeSession?.captureSession = captureSession

        // 4. Wire PCM forwarding, audio activity monitoring, and transcript streaming.
        let pcmPumpTask = Task<Void, Never> { [weak self] in
            for await chunk in captureSession.pcmChunks {
                if Task.isCancelled { return }
                do {
                    try await sttSession.append(chunk)
                } catch is CancellationError {
                    if !Task.isCancelled {
                        await self?.failCurrentSession(generation: generation, failure: .analysis, origin: .pcmPump)
                    }
                    return
                } catch {
                    if !Task.isCancelled {
                        await self?.failCurrentSession(
                            generation: generation,
                            failure: Self.mapProviderError(error),
                            origin: .pcmPump
                        )
                    }
                    return
                }
            }
        }

        let activityTask = Task<Void, Never> { [weak self] in
            for await bridgeEvent in captureSession.events {
                if Task.isCancelled { return }
                switch bridgeEvent {
                case .activity(let range, let isSpeechActive, let observedAt):
                    await self?.handleActivity(
                        range: range,
                        isSpeechActive: isSpeechActive,
                        observedAt: observedAt,
                        generation: generation,
                        sink: sink
                    )
                case .failure(let failure):
                    await self?.failCurrentSession(generation: generation, failure: failure, origin: .activity)
                    return
                }
            }
            if !Task.isCancelled {
                await self?.failCurrentSession(generation: generation, failure: .capture, origin: .activity)
            }
        }

        let transcriptTask = Task<Void, Never> { [weak self] in
            do {
                for try await event in sttSession.events {
                    if Task.isCancelled { return }
                    await self?.handleTranscriptEvent(event, generation: generation, sink: sink)
                }
                if !Task.isCancelled {
                    await self?.failCurrentSession(generation: generation, failure: .analysis, origin: .transcript)
                }
            } catch is CancellationError {
                if !Task.isCancelled {
                    await self?.failCurrentSession(generation: generation, failure: .analysis, origin: .transcript)
                }
            } catch {
                if !Task.isCancelled {
                    await self?.failCurrentSession(
                        generation: generation,
                        failure: Self.mapProviderError(error),
                        origin: .transcript
                    )
                }
            }
        }

        activeSession?.pcmPumpTask = pcmPumpTask
        activeSession?.activityTask = activityTask
        activeSession?.transcriptTask = transcriptTask
        sink.emitEvent(.providerSelected(sttSession.providerID, fallbackReason: preparedSession.fallbackInfo?.reason))
        sink.emitStatus(.listening)
    }

    private func prepareSTTSession(
        generation: UInt64,
        primaryProvider: any STTProvider,
        sink: GenerationEventSink
    ) async throws -> (session: any STTSession, fallbackInfo: STTProviderFallbackInfo?) {
        if primaryProvider.id == .apple {
            let session = try await prepareApplePrimarySession(
                generation: generation,
                provider: primaryProvider,
                sink: sink
            )
            return (session, nil)
        }

        // Non-Apple provider (e.g., tinyASR): never prompts for speech permission and never
        // implicitly triggers asset downloads on session start.
        let readiness = await primaryProvider.readiness(for: localeIdentifier)
        guard isCurrent(generation: generation), !Task.isCancelled else {
            throw CancellationError()
        }

        switch readiness {
        case .ready:
            do {
                let session = try await primaryProvider.createSession(
                    generation: generation,
                    localeIdentifier: localeIdentifier
                )
                return (session, nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let fallbackSession = await tryReadyFallbackSession(
                    generation: generation,
                    requestedProvider: primaryProvider.id,
                    reason: "Primary provider initialization failed."
                ) {
                    return fallbackSession
                }
                sink.emitEvent(.providerUnavailable(reason: "tinyASR could not initialize. Retry or repair the model in Transcription settings."))
                throw error
            }

        case .assetsMissing, .downloading:
            if let fallbackSession = await tryReadyFallbackSession(
                generation: generation,
                requestedProvider: primaryProvider.id,
                reason: "tinyASR Japanese model is not installed."
            ) {
                return fallbackSession
            }
            sink.emitEvent(.providerUnavailable(reason: "Download the tinyASR Japanese model in Transcription settings."))
            throw AudioFailure.assets

        case .assetsInvalid(let reason):
            if let fallbackSession = await tryReadyFallbackSession(
                generation: generation,
                requestedProvider: primaryProvider.id,
                reason: reason
            ) {
                return fallbackSession
            }
            sink.emitEvent(.providerUnavailable(reason: reason))
            throw AudioFailure.assets

        case .unsupportedLocale:
            if let fallbackSession = await tryReadyFallbackSession(
                generation: generation,
                requestedProvider: primaryProvider.id,
                reason: "Requested locale is unsupported by primary provider."
            ) {
                return fallbackSession
            }
            throw AudioFailure.unsupportedLocale

        case .needsPermission(let permission), .permissionDenied(let permission):
            if let fallbackSession = await tryReadyFallbackSession(
                generation: generation,
                requestedProvider: primaryProvider.id,
                reason: "Primary provider permission unavailable."
            ) {
                return fallbackSession
            }
            throw AudioFailure.denied(Self.mapPermission(permission))
        }
    }

    private func prepareApplePrimarySession(
        generation: UInt64,
        provider: any STTProvider,
        sink: GenerationEventSink
    ) async throws -> any STTSession {
        var readiness = await provider.readiness(for: localeIdentifier)
        guard isCurrent(generation: generation), !Task.isCancelled else {
            throw CancellationError()
        }

        if case .needsPermission(let permission) = readiness {
            let audioPermission = Self.mapPermission(permission)
            sink.emitStatus(.needsPermission(audioPermission))
            let granted = await provider.requestPermissionIfNeeded(for: localeIdentifier)
            guard isCurrent(generation: generation), !Task.isCancelled else {
                throw CancellationError()
            }
            guard granted else {
                throw AudioFailure.denied(audioPermission)
            }
            sink.emitStatus(.checking)
            readiness = await provider.readiness(for: localeIdentifier)
            guard isCurrent(generation: generation), !Task.isCancelled else {
                throw CancellationError()
            }
        }

        switch readiness {
        case .ready:
            break
        case .needsPermission(let permission), .permissionDenied(let permission):
            let audioPermission = Self.mapPermission(permission)
            sink.emitStatus(.needsPermission(audioPermission))
            throw AudioFailure.denied(audioPermission)
        case .unsupportedLocale:
            throw AudioFailure.unsupportedLocale
        case .assetsInvalid:
            throw AudioFailure.assets
        case .assetsMissing, .downloading:
            sink.emitStatus(.needsAssets)
            do {
                try await provider.installAssets(for: localeIdentifier) { fraction in
                    sink.emitStatus(.downloading(fraction: fraction))
                }
            } catch is CancellationError {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw AudioFailure.assets
            } catch let error as STTProviderError {
                throw Self.mapProviderError(error)
            } catch {
                throw AudioFailure.assets
            }
            guard isCurrent(generation: generation), !Task.isCancelled else {
                throw CancellationError()
            }
        }

        return try await provider.createSession(
            generation: generation,
            localeIdentifier: localeIdentifier
        )
    }

    /// Uses the fallback provider ONLY if its permissions and assets are already `.ready`
    /// (never prompts or initiates downloads on fallback).
    private func tryReadyFallbackSession(
        generation: UInt64,
        requestedProvider: STTProviderID,
        reason: String
    ) async -> (session: any STTSession, fallbackInfo: STTProviderFallbackInfo?)? {
        guard let fallbackProvider else {
            return nil
        }
        guard await fallbackProvider.readiness(for: localeIdentifier) == .ready else {
            return nil
        }
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return nil
        }
        do {
            let session = try await fallbackProvider.createSession(
                generation: generation,
                localeIdentifier: localeIdentifier
            )
            let info = STTProviderFallbackInfo(
                requestedProvider: requestedProvider,
                activeProvider: session.providerID,
                reason: reason
            )
            return (session, info)
        } catch {
            return nil
        }
    }

    // MARK: - Signal Handling

    private func handleTranscriptEvent(
        _ event: STTTranscriptEvent,
        generation: UInt64,
        sink: GenerationEventSink
    ) {
        guard event.generation == generation else {
            return
        }
        if event.isFinal {
            handleFinal(event.transcriptSegment, generation: generation, sink: sink)
        } else {
            handleVolatile(event.transcriptSegment, generation: generation, sink: sink)
        }
    }

    private func handleVolatile(
        _ segment: TranscriptSegment,
        generation: UInt64,
        sink: GenerationEventSink
    ) {
        guard var session = activeSession, session.generation == generation else {
            return
        }
        guard let valid = session.detector.ingestVolatile(segment) else {
            return
        }
        // Coalesce identical volatile previews only; never drop finals or questions.
        guard session.lastVolatile != valid else {
            activeSession = session
            return
        }
        session.lastVolatile = valid
        activeSession = session
        sink.emitEvent(.volatile(valid))
    }

    private func handleFinal(
        _ segment: TranscriptSegment,
        generation: UInt64,
        sink: GenerationEventSink
    ) {
        guard var session = activeSession, session.generation == generation else {
            return
        }
        let detectedAt = clock.now
        let outcome = session.detector.ingestFinalOutcome(segment, at: detectedAt)
        if outcome.acceptedSegment != nil {
            session.lastVolatile = nil
        }
        activeSession = session

        if let accepted = outcome.acceptedSegment {
            sink.emitEvent(.final(accepted))
        }
        if let question = outcome.detectedQuestion {
            sink.emitEvent(.questionEnd(question))
        }
    }

    private func handleActivity(
        range: Range<Duration>,
        isSpeechActive: Bool,
        observedAt: ContinuousClock.Instant,
        generation: UInt64,
        sink: GenerationEventSink
    ) {
        guard var session = activeSession, session.generation == generation else {
            return
        }
        // Separate audio signal observation time from the detection instant stamped by the service clock.
        let detectedAt = clock.now
        let detectedQuestions = session.detector.ingestAudioActivityBatch(
            range: range,
            isSpeechActive: isSpeechActive,
            observedAt: observedAt,
            detectedAt: detectedAt
        )
        activeSession = session

        for question in detectedQuestions {
            sink.emitEvent(.questionEnd(question))
        }
    }

    // MARK: - Error Mapping

    private static func mapPermission(_ permission: STTPermissionKind) -> AudioPermission {
        switch permission {
        case .speech:
            return .speech
        }
    }

    private static func mapProviderError(_ error: any Error) -> AudioFailure {
        if let audioFailure = error as? AudioFailure {
            return audioFailure
        }
        guard let providerError = error as? STTProviderError else {
            return .analysis
        }
        switch providerError {
        case .permissionDenied(let kind):
            return .denied(mapPermission(kind))
        case .unsupportedLocale:
            return .unsupportedLocale
        case .assetsMissing, .assetsInvalid:
            return .assets
        case .invalidAudioFormat:
            return .conversion
        case .initializationFailed, .runtimeFailure, .generationMismatch:
            return .analysis
        }
    }
}

// MARK: - Live macOS 26 ScreenCaptureKit Audio-Only Backend

/// Concurrency invariant (`@unchecked Sendable`):
/// - Immutable hardware handles (`stream`, `proxy`, `bridge`, `stopRelay`) plus lock-guarded
///   lifecycle state (`isStopped`, `eventContinuation`, `bridgeTask`) ensure idempotent teardown.
private final class LiveScreenCaptureSession: SystemAudioCaptureSession, @unchecked Sendable {
    private struct State {
        var isStopped: Bool = false
        var eventContinuation: AsyncStream<AudioBridgeEvent>.Continuation?
        var bridgeTask: Task<Void, Never>?
    }

    let pcmChunks: AsyncStream<STTPCMChunk>
    let events: AsyncStream<AudioBridgeEvent>

    private let stream: SCStream
    private let proxy: ScreenCaptureAudioOutputProxy
    private let bridge: AudioInputBridge
    private let stopRelay: CaptureSessionStopRelay<LiveScreenCaptureSession>
    private let lock: OSAllocatedUnfairLock<State>

    init(
        stream: SCStream,
        proxy: ScreenCaptureAudioOutputProxy,
        bridge: AudioInputBridge,
        stopRelay: CaptureSessionStopRelay<LiveScreenCaptureSession>,
        events: AsyncStream<AudioBridgeEvent>,
        eventContinuation: AsyncStream<AudioBridgeEvent>.Continuation
    ) {
        self.stream = stream
        self.proxy = proxy
        self.bridge = bridge
        self.stopRelay = stopRelay
        self.pcmChunks = bridge.pcmChunks
        self.events = events
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                isStopped: false,
                eventContinuation: eventContinuation,
                bridgeTask: nil
            )
        )
    }

    deinit {
        stopRelay.detach()
    }

    func attachBridgeTask(_ task: Task<Void, Never>) {
        let alreadyStopped: Bool = lock.withLock { state in
            if state.isStopped {
                return true
            }
            state.bridgeTask = task
            return false
        }
        if alreadyStopped {
            task.cancel()
        }
    }

    func emitEvent(_ event: AudioBridgeEvent) {
        let continuation: AsyncStream<AudioBridgeEvent>.Continuation? = lock.withLock { state in
            guard !state.isStopped else { return nil }
            return state.eventContinuation
        }
        continuation?.yield(event)
    }

    func finishEvents() {
        let continuation: AsyncStream<AudioBridgeEvent>.Continuation? = lock.withLock { state in
            let cont = state.eventContinuation
            state.eventContinuation = nil
            return cont
        }
        continuation?.finish()
    }

    func stop() async {
        let snapshot: (
            shouldTearDown: Bool,
            continuation: AsyncStream<AudioBridgeEvent>.Continuation?,
            bridgeTask: Task<Void, Never>?
        ) = lock.withLock { state in
            guard !state.isStopped else {
                return (false, nil, nil)
            }
            state.isStopped = true
            let cont = state.eventContinuation
            let task = state.bridgeTask
            state.eventContinuation = nil
            state.bridgeTask = nil
            return (true, cont, task)
        }

        guard snapshot.shouldTearDown else {
            stopRelay.detach()
            return
        }

        stopRelay.detach()

        do {
            try await stream.stopCapture()
        } catch {
            // Stream may already have stopped due to error or revocation.
        }
        do {
            try stream.removeStreamOutput(proxy, type: .audio)
        } catch {
            // Output may already be detached.
        }

        bridge.close()

        snapshot.bridgeTask?.cancel()
        if let bridgeTask = snapshot.bridgeTask {
            await bridgeTask.value
        }

        snapshot.continuation?.finish()
    }
}

struct LiveScreenCaptureBackend: SystemAudioCaptureBackend {
    private static let zoomBundleIdentifier = "us.zoom.xos"

    func checkSystemAudioPermission() async -> AudioPermissionCheckResult {
        if CGPreflightScreenCaptureAccess() {
            return .granted
        }
        return .needsPrompt
    }

    func requestSystemAudioPermission() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            return true
        } catch {
            return false
        }
    }

    func startCapture(
        generation: UInt64,
        targetFormat: STTPCMFormat
    ) async throws -> any SystemAudioCaptureSession {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
        } catch is CancellationError {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AudioFailure.capture
        } catch {
            throw ScreenCaptureAudioOutputProxy.classifyStreamError(error)
        }

        guard let display = Self.selectDisplayForZoomPlayback(in: content) else {
            throw AudioFailure.capture
        }

        let filter = SCContentFilter(
            display: display,
            excludingApplications: [],
            exceptingWindows: []
        )

        // System audio only: capturesAudio = true, captureMicrophone = false,
        // excludesCurrentProcessAudio = true. Never register .screen or .microphone outputs.
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = false
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.showsCursor = false
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let bridge = AudioInputBridge(
            generation: generation,
            targetFormat: targetFormat
        )

        let (eventStream, eventContinuation) = AsyncStream.makeStream(
            of: AudioBridgeEvent.self,
            bufferingPolicy: .unbounded
        )

        let stopRelay = CaptureSessionStopRelay<LiveScreenCaptureSession>()
        let proxy = ScreenCaptureAudioOutputProxy(
            generation: generation,
            bridge: bridge,
            onStreamStopped: { _, failure in
                stopRelay.currentTarget()?.emitEvent(.failure(failure))
            }
        )

        let stream = SCStream(filter: filter, configuration: configuration, delegate: proxy)
        do {
            try stream.addStreamOutput(
                proxy,
                type: .audio,
                sampleHandlerQueue: bridge.processingQueue
            )
        } catch {
            stopRelay.detach()
            bridge.close()
            eventContinuation.finish()
            throw AudioFailure.capture
        }

        let session = LiveScreenCaptureSession(
            stream: stream,
            proxy: proxy,
            bridge: bridge,
            stopRelay: stopRelay,
            events: eventStream,
            eventContinuation: eventContinuation
        )
        stopRelay.attach(session)

        let bridgeTask = Task<Void, Never> { [weak session] in
            for await event in bridge.events {
                if Task.isCancelled { return }
                session?.emitEvent(event)
                if case .failure = event {
                    return
                }
            }
            if !Task.isCancelled {
                session?.finishEvents()
            }
        }
        session.attachBridgeTask(bridgeTask)

        do {
            try await stream.startCapture()
        } catch is CancellationError {
            await session.stop()
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AudioFailure.capture
        } catch {
            await session.stop()
            throw ScreenCaptureAudioOutputProxy.classifyStreamError(error)
        }

        return session
    }

    private static func selectDisplayForZoomPlayback(in content: SCShareableContent) -> SCDisplay? {
        if let zoomWindow = content.windows.first(where: {
            $0.owningApplication?.bundleIdentifier == zoomBundleIdentifier
        }) {
            if let matchingDisplay = content.displays.first(where: {
                $0.frame.intersects(zoomWindow.frame)
            }) {
                return matchingDisplay
            }
        }
        return content.displays.first
    }
}
