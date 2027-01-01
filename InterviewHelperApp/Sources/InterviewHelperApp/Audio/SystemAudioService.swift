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
    case checkedAtStart
    case needsPrompt
    case denied
}

enum CaptureStartupError: Error, Equatable {
    // Only API unavailability is currently verified to be safe for compatibility fallback.
    case unsupportedTapAPI
    case compatibilityDeclined
}

struct NativeCaptureStartFailure: Error {
    let failure: AudioFailure
    let cleanup: Task<Void, Never>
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
    var terminalFailure: AudioFailure? { get }
    func retireInput()
    func stop() async
}

extension SystemAudioCaptureSession {
    var terminalFailure: AudioFailure? { nil }
    func retireInput() {}
}

protocol SystemAudioCaptureBackend: Sendable {
    func canStartNewCapture() async -> Bool
    func checkSystemAudioPermission() async -> AudioPermissionCheckResult
    func requestSystemAudioPermission() async -> Bool
    func startCapture(
        generation: UInt64,
        targetFormat: STTPCMFormat
    ) async throws -> any SystemAudioCaptureSession
}

extension SystemAudioCaptureBackend {
    func canStartNewCapture() async -> Bool { true }
}

final class CaptureDisposalGate: Sendable {
    private let blocked = OSAllocatedUnfairLock(initialState: false)
    var canStart: Bool { blocked.withLock { !$0 } }
    func block() { blocked.withLock { $0 = true } }
}

struct STTProviderFallbackInfo: Sendable, Equatable {
    let requestedProvider: STTProviderID
    let activeProvider: STTProviderID
    let reason: String
}

// MARK: - SystemAudioService Actor

actor SystemAudioService: InterviewAudioService {
    /// Serializes status progress callbacks with generation events and terminal delivery.
    private final class GenerationEventSink: @unchecked Sendable {
        private struct State {
            var isFinished = false
            var lastStatus: AudioStatus?
            var shownPermissions: [AudioPermission] = []
        }

        let queue = BoundedTranscriptQueue<AudioEvent>()
        private let lock = OSAllocatedUnfairLock(initialState: State())
        private let onOverflow: @Sendable () -> Void

        init(onOverflow: @escaping @Sendable () -> Void) {
            self.onOverflow = onOverflow
        }

        func emitStatus(_ status: AudioStatus) {
            lock.withLock { state in
                guard state.lastStatus != status else { return }
                if case .needsPermission(let permission) = status {
                    guard !state.shownPermissions.contains(permission) else { return }
                    state.shownPermissions.append(permission)
                }
                state.lastStatus = status
                emit(.status(status), previewID: nil, state: &state)
            }
        }

        func emitEvent(_ event: AudioEvent, previewID: UInt64? = nil) {
            lock.withLock { emit(event, previewID: previewID, state: &$0) }
        }

        private func emit(_ event: AudioEvent, previewID: UInt64?, state: inout State) {
            guard !state.isFinished else { return }
            if !queue.yield(event, previewID: previewID) {
                finish(.failed(.discontinuity), state: &state)
                onOverflow()
            }
        }

        func finish(withTerminalStatus status: AudioStatus?) {
            lock.withLock { finish(status, state: &$0) }
        }

        private func finish(_ status: AudioStatus?, state: inout State) {
            guard !state.isFinished else { return }
            state.isFinished = true
            queue.finish(terminal: status.map { .status($0) }) { event in
                switch event {
                case .status, .providerSelected, .providerUnavailable: true
                case .playbackQuiet, .volatile, .final, .questionEnd: false
                }
            }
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

    private let disposalGate: CaptureDisposalGate
    private let captureBackend: any SystemAudioCaptureBackend
    private let requestCompatibilityConsent: @Sendable () async -> Bool
    private let screenCaptureFallback: (any SystemAudioCaptureBackend)?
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

    init(
        experimentalProvider: (any STTProvider)? = nil,
        requestCompatibilityConsent: @escaping @Sendable () async -> Bool = { false }
    ) {
        let appleProvider = AppleSTTProvider()
        self.init(
            requestCompatibilityConsent: requestCompatibilityConsent,
            providerSelector: { appleProvider },
            fallbackProvider: experimentalProvider == nil ? nil : appleProvider,
            experimentalProvider: experimentalProvider
        )
    }

    init(
        disposalGate: CaptureDisposalGate = CaptureDisposalGate(),
        captureBackend: (any SystemAudioCaptureBackend)? = nil,
        screenCaptureFallback: (any SystemAudioCaptureBackend)? = nil,
        requestCompatibilityConsent: @escaping @Sendable () async -> Bool = { false },
        providerSelector: @escaping @Sendable () -> any STTProvider,
        fallbackProvider: (any STTProvider)? = nil,
        experimentalProvider: (any STTProvider)? = nil,
        localeIdentifier: String = "ja-JP",
        detectorConfiguration: QuestionDetector.Configuration = QuestionDetector.Configuration(),
        clock: any AudioPipelineClock = SystemAudioClock()
    ) {
        self.disposalGate = disposalGate
        self.captureBackend = captureBackend ?? LiveCoreAudioTapBackend()
        self.screenCaptureFallback = screenCaptureFallback ?? (
            captureBackend == nil ? LiveScreenCaptureBackend(disposalGate: disposalGate) : nil
        )
        self.requestCompatibilityConsent = requestCompatibilityConsent
        self.providerSelector = providerSelector
        self.experimentalProvider = experimentalProvider
        self.fallbackProvider = fallbackProvider
        self.localeIdentifier = localeIdentifier
        self.detectorConfiguration = detectorConfiguration
        self.clock = clock
    }

    init(
        captureBackend: (any SystemAudioCaptureBackend)? = nil,
        screenCaptureFallback: (any SystemAudioCaptureBackend)? = nil,
        requestCompatibilityConsent: @escaping @Sendable () async -> Bool = { false },
        provider: any STTProvider,
        fallbackProvider: (any STTProvider)? = nil,
        localeIdentifier: String = "ja-JP",
        detectorConfiguration: QuestionDetector.Configuration = QuestionDetector.Configuration(),
        clock: any AudioPipelineClock = SystemAudioClock()
    ) {
        self.init(
            captureBackend: captureBackend,
            screenCaptureFallback: screenCaptureFallback,
            requestCompatibilityConsent: requestCompatibilityConsent,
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

        let sink = GenerationEventSink { [weak self] in
            Task {
                await self?.failCurrentSession(generation: generation, failure: .discontinuity, origin: .consumer)
            }
        }
        let queue = sink.queue
        let stream = AsyncStream<AudioEvent>(unfolding: {
            try? await queue.next()
        }, onCancel: { [weak self] in
            Task {
                await self?.handleConsumerCancellation(generation: generation)
            }
        })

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
        old.captureSession?.retireInput()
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
        case consumer
        case runLoop
        case pcmPump
        case activity
        case transcript
    }

    private func failCurrentSession(
        generation: UInt64,
        failure: AudioFailure,
        origin: SessionFailureOrigin,
        terminalStatus: AudioStatus? = nil,
        startupCleanup: Task<Void, Never>? = nil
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
        capture?.retireInput()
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
            if let startupCleanup {
                await startupCleanup.value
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
        case .consumer:
            callerTask = nil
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
        if case .denied(let permission) = failure {
            current.sink.emitStatus(.needsPermission(permission))
        }
        current.sink.finish(withTerminalStatus: terminalStatus ?? .failed(failure))
        await teardown.value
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

        let tapDisposed = await captureBackend.canStartNewCapture()
        guard isCurrent(generation: generation), !Task.isCancelled else { return }
        guard tapDisposed, disposalGate.canStart else {
            await failCurrentSession(generation: generation, failure: .capture, origin: .runLoop)
            return
        }

        // 1. Handle permissions that can be checked before capture starts.
        let systemPermission = await captureBackend.checkSystemAudioPermission()
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return
        }
        switch systemPermission {
        case .granted, .checkedAtStart:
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

        // 3. Start capture targeting the provider's PCM format.
        let captureSession: any SystemAudioCaptureSession
        let listeningStatus: AudioStatus
        do {
            (captureSession, listeningStatus) = try await startCapture(
                generation: generation,
                targetFormat: sttSession.requiredPCMFormat,
                systemPermission: systemPermission,
                sink: sink
            )
        } catch let failure as NativeCaptureStartFailure {
            if isCurrent(generation: generation), !Task.isCancelled {
                await failCurrentSession(
                    generation: generation, failure: failure.failure, origin: .runLoop,
                    startupCleanup: failure.cleanup
                )
            } else {
                await failure.cleanup.value
            }
            return
        } catch CaptureStartupError.compatibilityDeclined {
            if isCurrent(generation: generation), !Task.isCancelled {
                await failCurrentSession(
                    generation: generation, failure: .capture, origin: .runLoop, terminalStatus: .stopped
                )
            }
            return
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
            return
        }

        activeSession?.captureSession = captureSession
        if let failure = captureSession.terminalFailure {
            await failCurrentSession(generation: generation, failure: failure, origin: .runLoop)
            return
        }
        activeProviderID = sttSession.providerID
        activeFallbackInfo = preparedSession.fallbackInfo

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
            if !Task.isCancelled {
                await self?.failCurrentSession(
                    generation: generation, failure: captureSession.terminalFailure ?? .capture, origin: .pcmPump
                )
            }
        }

        let activityTask = Task<Void, Never> { [weak self] in
            var quietStart: Duration?
            var showingQuietGuidance = false
            for await bridgeEvent in captureSession.events {
                if Task.isCancelled { return }
                switch bridgeEvent {
                case .activity(let range, let isSpeechActive, let observedAt):
                    if isSpeechActive {
                        quietStart = nil
                        if showingQuietGuidance {
                            showingQuietGuidance = false
                            sink.emitEvent(.playbackQuiet(false))
                        }
                    } else {
                        let start = quietStart ?? range.lowerBound
                        quietStart = start
                        if !showingQuietGuidance, range.upperBound - start >= .seconds(8) {
                            showingQuietGuidance = true
                            sink.emitEvent(.playbackQuiet(true))
                        }
                    }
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
        sink.emitStatus(listeningStatus)
    }

    private func startCapture(
        generation: UInt64,
        targetFormat: STTPCMFormat,
        systemPermission: AudioPermissionCheckResult,
        sink: GenerationEventSink
    ) async throws -> (any SystemAudioCaptureSession, AudioStatus) {
        if systemPermission == .checkedAtStart {
            sink.emitStatus(.needsPermission(.systemAudio))
        }

        do {
            let session = try await captureBackend.startCapture(
                generation: generation, targetFormat: targetFormat
            )
            return (session, systemPermission == .checkedAtStart ? .listeningWithCoreAudio : .listening)
        } catch CaptureStartupError.unsupportedTapAPI {
            try Task.checkCancellation()
            guard isCurrent(generation: generation) else { throw CancellationError() }
            guard let screenCaptureFallback else { throw AudioFailure.capture }

            guard await requestCompatibilityConsent() else {
                throw CaptureStartupError.compatibilityDeclined
            }
            try Task.checkCancellation()
            guard isCurrent(generation: generation) else { throw CancellationError() }

            let permission = await screenCaptureFallback.checkSystemAudioPermission()
            try Task.checkCancellation()
            guard isCurrent(generation: generation) else { throw CancellationError() }
            if permission != .granted {
                sink.emitStatus(.needsPermission(.screenCaptureFallback))
            }
            switch permission {
            case .denied:
                throw AudioFailure.denied(.screenCaptureFallback)
            case .needsPrompt:
                let granted = await screenCaptureFallback.requestSystemAudioPermission()
                try Task.checkCancellation()
                guard isCurrent(generation: generation) else { throw CancellationError() }
                guard granted else { throw AudioFailure.denied(.screenCaptureFallback) }
            case .granted, .checkedAtStart:
                break
            }
            let session = try await screenCaptureFallback.startCapture(
                generation: generation, targetFormat: targetFormat
            )
            return (session, .listeningWithScreenCaptureFallback)
        }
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
            handleVolatile(event.transcriptSegment, segmentID: event.segmentID, generation: generation, sink: sink)
        }
    }

    private func handleVolatile(
        _ segment: TranscriptSegment,
        segmentID: UInt64,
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
        sink.emitEvent(.volatile(valid), previewID: segmentID)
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
        case .discontinuity:
            return .discontinuity
        case .invalidAudioFormat:
            return .conversion
        case .initializationFailed, .runtimeFailure, .generationMismatch:
            return .analysis
        }
    }
}

// MARK: - Live macOS 26 ScreenCaptureKit Audio-Only Backend

/// Native stop and output removal have one owner. Concurrent callers await its task.
private final class LiveScreenCaptureSession: SystemAudioCaptureSession, @unchecked Sendable {
    let pcmChunks: AsyncStream<STTPCMChunk>
    let events: AsyncStream<AudioBridgeEvent>
    var terminalFailure: AudioFailure? { bridge.terminalFailure }
    var isDisposed: Bool { state.withLock { $0.disposed } }

    private let stream: SCStream
    private let proxy: ScreenCaptureAudioOutputProxy
    private let streamEnded: OSAllocatedUnfairLock<Bool>
    private let disposalGate: CaptureDisposalGate
    private let bridge: AudioInputBridge

    private struct State {
        var started = false
        var disposed = false
        var cleanup: Task<Void, Never>?
        var watchdog: DispatchSourceTimer?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        stream: SCStream, proxy: ScreenCaptureAudioOutputProxy, bridge: AudioInputBridge,
        streamEnded: OSAllocatedUnfairLock<Bool>, disposalGate: CaptureDisposalGate
    ) {
        self.stream = stream
        self.proxy = proxy
        self.streamEnded = streamEnded
        self.disposalGate = disposalGate
        self.bridge = bridge
        self.pcmChunks = bridge.pcmChunks
        self.events = bridge.events
    }

    func markStarted() {
        let startedAt = ContinuousClock.now
        let watchdog = DispatchSource.makeTimerSource(queue: bridge.processingQueue)
        watchdog.schedule(deadline: .now() + .seconds(3), repeating: .milliseconds(250))
        watchdog.setEventHandler { [bridge] in
            bridge.checkInputLiveness(since: startedAt)
        }
        state.withLock {
            $0.started = true
            $0.watchdog = watchdog
            watchdog.resume()
        }
    }

    func retireInput() {
        state.withLock {
            $0.watchdog?.cancel()
            $0.watchdog = nil
        }
        bridge.close()
    }

    func stop() async {
        retireInput()
        let cleanup = state.withLock { state in
            if let cleanup = state.cleanup { return cleanup }

            let started = state.started
            let cleanup = Task {
                var stopped = !started
                if started {
                    do {
                        try await self.stream.stopCapture()
                        stopped = true
                    } catch {
                        // An already terminated stream has no running capture to stop.
                        stopped = self.streamEnded.withLock { $0 }
                    }
                }

                var detached = false
                do {
                    try self.stream.removeStreamOutput(self.proxy, type: .audio)
                    detached = true
                } catch {
                    // Keep the stream and proxy if native disposal cannot be established.
                }
                await self.bridge.drainProcessingQueue()
                let disposed = stopped && detached
                if !disposed { self.disposalGate.block() }
                self.state.withLock { $0.disposed = disposed }
            }
            state.cleanup = cleanup
            return cleanup
        }
        await cleanup.value
    }
}

actor LiveScreenCaptureBackend: SystemAudioCaptureBackend {
    private let disposalGate: CaptureDisposalGate

    init(disposalGate: CaptureDisposalGate) {
        self.disposalGate = disposalGate
    }

    private var previousSession: LiveScreenCaptureSession?
    private static let zoomBundleIdentifier = "us.zoom.xos"

    func canStartNewCapture() async -> Bool { previousSession?.isDisposed != false }

    func checkSystemAudioPermission() async -> AudioPermissionCheckResult {
        CGPreflightScreenCaptureAccess() ? .granted : .checkedAtStart
    }

    func requestSystemAudioPermission() async -> Bool { false }

    func startCapture(
        generation: UInt64,
        targetFormat: STTPCMFormat
    ) async throws -> any SystemAudioCaptureSession {
        try Task.checkCancellation()
        guard previousSession?.isDisposed != false else { throw AudioFailure.capture }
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

        try Task.checkCancellation()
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

        let streamEnded = OSAllocatedUnfairLock(initialState: false)
        let proxy = ScreenCaptureAudioOutputProxy(
            generation: generation,
            bridge: bridge,
            onStreamStopped: { _, failure in
                streamEnded.withLock { $0 = true }
                bridge.processingQueue.async {
                    bridge.failCaptureOnProcessingQueue(failure)
                }
            }
        )

        let stream = SCStream(filter: filter, configuration: configuration, delegate: proxy)
        do {
            try stream.addStreamOutput(proxy, type: .audio, sampleHandlerQueue: bridge.processingQueue)
        } catch {
            bridge.close()
            throw AudioFailure.capture
        }

        let session = LiveScreenCaptureSession(
            stream: stream, proxy: proxy, bridge: bridge, streamEnded: streamEnded, disposalGate: disposalGate
        )
        previousSession = session
        do {
            try Task.checkCancellation()
            try await stream.startCapture()
            session.markStarted()
            try await bridge.waitForInput()
        } catch {
            session.retireInput()
            let cleanup = Task { await session.stop() }
            if Task.isCancelled {
                await cleanup.value
                throw CancellationError()
            }
            let failure = (error as? AudioFailure) ?? ScreenCaptureAudioOutputProxy.classifyStreamError(error)
            throw NativeCaptureStartFailure(failure: failure, cleanup: cleanup)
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
