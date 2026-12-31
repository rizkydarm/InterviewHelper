import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import NoteCore
import os
import ScreenCaptureKit
import Speech

// MARK: - Injectable Pipeline Abstractions

enum AudioPermissionCheckResult: Sendable, Equatable {
    case granted
    case needsPrompt
    case denied
}

enum LiveTranscriptSignal: Sendable, Equatable {
    case volatile(TranscriptSegment)
    case final(TranscriptSegment)
    case activity(range: Range<Duration>, isSpeechActive: Bool, observedAt: ContinuousClock.Instant)
    case failure(AudioFailure)
    case endedUnexpectedly
}

protocol PreparedTranscriptionContext: Sendable {
    func cancel() async
}

protocol AudioCaptureSession: Sendable {
    var signals: AsyncStream<LiveTranscriptSignal> { get }
    func stop() async
}

protocol AudioPipelineClock: Sendable {
    var now: ContinuousClock.Instant { get }
}

struct SystemAudioClock: AudioPipelineClock {
    var now: ContinuousClock.Instant { ContinuousClock().now }
}

protocol AudioPipelineBackend: Sendable {
    func checkSystemAudioPermission() async -> AudioPermissionCheckResult
    func requestSystemAudioPermission() async -> Bool
    func checkSpeechPermission() async -> AudioPermissionCheckResult
    func requestSpeechPermission() async -> Bool
    func prepareTranscriptionAndAssets(
        generation: UInt64,
        onStatus: @escaping @Sendable (AudioStatus) -> Void
    ) async throws -> any PreparedTranscriptionContext
    func startCaptureSession(
        generation: UInt64,
        prepared: any PreparedTranscriptionContext
    ) async throws -> any AudioCaptureSession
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
        var prepared: (any PreparedTranscriptionContext)?
        var captureSession: (any AudioCaptureSession)?
        var runTask: Task<Void, Never>?
    }

    private let backend: any AudioPipelineBackend
    private let detectorConfiguration: QuestionDetector.Configuration
    private let clock: any AudioPipelineClock

    private var highestGeneration: UInt64 = 0
    private var activeSession: ActiveSession?
    private var pendingTeardownTask: Task<Void, Never>?

    init() {
        self.backend = LiveAudioPipelineBackend()
        self.detectorConfiguration = QuestionDetector.Configuration()
        self.clock = SystemAudioClock()
    }

    init(
        backend: any AudioPipelineBackend,
        detectorConfiguration: QuestionDetector.Configuration = QuestionDetector.Configuration(),
        clock: any AudioPipelineClock = SystemAudioClock()
    ) {
        self.backend = backend
        self.detectorConfiguration = detectorConfiguration
        self.clock = clock
    }

    func start(generation: UInt64) -> AsyncStream<AudioEvent> {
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
            prepared: nil,
            captureSession: nil,
            runTask: nil
        )

        let runTask = Task { [weak self] in
            _ = await self?.runSession(
                generation: generation,
                sink: sink,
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
        old.detector.reset()
        old.lastVolatile = nil
        old.sink.finish(withTerminalStatus: terminalStatus)

        let oldPrepared = old.prepared
        let oldCapture = old.captureSession
        let oldRunTask = old.runTask
        oldRunTask?.cancel()

        let newTeardown = Task<Void, Never> {
            if let existingTeardown {
                await existingTeardown.value
            }
            if let oldCapture {
                await oldCapture.stop()
            } else if let oldPrepared {
                await oldPrepared.cancel()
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

    private func takePreparedOwnership(generation: UInt64) -> (any PreparedTranscriptionContext)? {
        guard var current = activeSession, current.generation == generation else {
            return nil
        }
        let owned = current.prepared
        current.prepared = nil
        activeSession = current
        return owned
    }

    private func failCurrentSession(generation: UInt64, failure: AudioFailure) async {
        guard var current = activeSession, current.generation == generation else {
            return
        }
        activeSession = nil
        current.detector.reset()
        current.lastVolatile = nil

        let prepared = current.prepared
        let capture = current.captureSession
        let existingTeardown = pendingTeardownTask

        let teardown = Task<Void, Never> {
            if let existingTeardown {
                await existingTeardown.value
            }
            if let capture {
                await capture.stop()
            } else if let prepared {
                await prepared.cancel()
            }
        }
        pendingTeardownTask = teardown
        await teardown.value

        // Emit terminal failure and finish stream only after capture/prepared teardown completes.
        current.sink.finish(withTerminalStatus: .failed(failure))
    }

    private func runSession(
        generation: UInt64,
        sink: GenerationEventSink,
        priorTeardown: Task<Void, Never>?
    ) async {
        if let priorTeardown {
            await priorTeardown.value
        }
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return
        }

        // 1. System audio permission (ScreenCaptureKit only; never microphone).
        let systemPermission = await backend.checkSystemAudioPermission()
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return
        }
        switch systemPermission {
        case .granted:
            break
        case .denied:
            sink.emitStatus(.needsPermission(.systemAudio))
            await failCurrentSession(generation: generation, failure: .denied(.systemAudio))
            return
        case .needsPrompt:
            sink.emitStatus(.needsPermission(.systemAudio))
            let granted = await backend.requestSystemAudioPermission()
            guard isCurrent(generation: generation), !Task.isCancelled else {
                return
            }
            guard granted else {
                await failCurrentSession(generation: generation, failure: .denied(.systemAudio))
                return
            }
            sink.emitStatus(.checking)
        }

        // 2. Speech permission (only when required by target Info.plist / platform).
        let speechPermission = await backend.checkSpeechPermission()
        guard isCurrent(generation: generation), !Task.isCancelled else {
            return
        }
        switch speechPermission {
        case .granted:
            break
        case .denied:
            sink.emitStatus(.needsPermission(.speech))
            await failCurrentSession(generation: generation, failure: .denied(.speech))
            return
        case .needsPrompt:
            sink.emitStatus(.needsPermission(.speech))
            let granted = await backend.requestSpeechPermission()
            guard isCurrent(generation: generation), !Task.isCancelled else {
                return
            }
            guard granted else {
                await failCurrentSession(generation: generation, failure: .denied(.speech))
                return
            }
            sink.emitStatus(.checking)
        }

        // 3. Locale & on-device ja-JP asset provisioning via SpeechTranscriber + AssetInventory.
        let prepared: any PreparedTranscriptionContext
        do {
            prepared = try await backend.prepareTranscriptionAndAssets(
                generation: generation,
                onStatus: { status in
                    sink.emitStatus(status)
                }
            )
        } catch is CancellationError {
            if isCurrent(generation: generation), !Task.isCancelled {
                await failCurrentSession(generation: generation, failure: .assets)
            }
            return
        } catch let failure as AudioFailure {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: failure)
            }
            return
        } catch {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: .assets)
            }
            return
        }

        guard isCurrent(generation: generation), !Task.isCancelled else {
            await prepared.cancel()
            return
        }
        activeSession?.prepared = prepared

        // 4. Start ScreenCaptureKit audio-only capture + SpeechAnalyzer pipeline.
        // Ownership of `prepared` now lives exclusively on `activeSession.prepared`:
        // `failCurrentSession` (on failure while current) or `retireActiveSession` (on stop/supersession)
        // performs the single teardown call.
        let captureSession: any AudioCaptureSession
        do {
            captureSession = try await backend.startCaptureSession(
                generation: generation,
                prepared: prepared
            )
        } catch is CancellationError {
            if isCurrent(generation: generation), !Task.isCancelled {
                await failCurrentSession(generation: generation, failure: .capture)
            } else if let ownedPrepared = takePreparedOwnership(generation: generation) {
                await ownedPrepared.cancel()
            }
            return
        } catch let failure as AudioFailure {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: failure)
            }
            return
        } catch {
            if isCurrent(generation: generation) {
                await failCurrentSession(generation: generation, failure: .capture)
            }
            return
        }

        guard isCurrent(generation: generation), !Task.isCancelled else {
            await captureSession.stop()
            return
        }

        activeSession?.prepared = nil
        activeSession?.captureSession = captureSession
        sink.emitStatus(.listening)

        // 5. Consume generation-scoped audio activity and transcription signals.
        for await signal in captureSession.signals {
            guard isCurrent(generation: generation), !Task.isCancelled else {
                return
            }

            switch signal {
            case .volatile(let segment):
                handleVolatile(segment, generation: generation, sink: sink)
            case .final(let segment):
                handleFinal(segment, generation: generation, sink: sink)
            case .activity(let range, let isSpeechActive, let observedAt):
                handleActivity(
                    range: range,
                    isSpeechActive: isSpeechActive,
                    observedAt: observedAt,
                    generation: generation,
                    sink: sink
                )
            case .failure(let failure):
                await failCurrentSession(generation: generation, failure: failure)
                return
            case .endedUnexpectedly:
                await failCurrentSession(generation: generation, failure: .capture)
                return
            }
        }

        // Reaching end of signal stream while still active is an unexpected capture failure.
        if isCurrent(generation: generation), !Task.isCancelled {
            await failCurrentSession(generation: generation, failure: .capture)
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

// MARK: - Single-Shot Analyzer Teardown Owner

/// Single teardown owner shared across prepared context and capture session layers so the
/// underlying analyzer is cancelled strictly once regardless of which layer tears down first.
final class AnalyzerTeardownOwner: @unchecked Sendable {
    private let hasCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let cancelAction: @Sendable () async -> Void

    init(cancelAction: @escaping @Sendable () async -> Void) {
        self.cancelAction = cancelAction
    }

    func cancelIfNeeded() async {
        let shouldCancel = hasCancelled.withLock { alreadyCancelled -> Bool in
            guard !alreadyCancelled else {
                return false
            }
            alreadyCancelled = true
            return true
        }
        guard shouldCancel else {
            return
        }
        await cancelAction()
    }
}

// MARK: - Live macOS 26 ScreenCaptureKit + SpeechAnalyzer Backend

/// Concurrency invariant (`@unchecked Sendable`):
/// - Holds immutable references to `SpeechTranscriber`, `SpeechAnalyzer`, and `AVAudioFormat`
///   transferred once from preparation to capture session start or cancelled once via
///   `analyzerTeardown`.
private final class LivePreparedTranscriptionContext: PreparedTranscriptionContext, @unchecked Sendable {
    let transcriber: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let analyzerFormat: AVAudioFormat
    let analyzerTeardown: AnalyzerTeardownOwner

    init(
        transcriber: SpeechTranscriber,
        analyzer: SpeechAnalyzer,
        analyzerFormat: AVAudioFormat,
        analyzerTeardown: AnalyzerTeardownOwner
    ) {
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.analyzerFormat = analyzerFormat
        self.analyzerTeardown = analyzerTeardown
    }

    func cancel() async {
        await analyzerTeardown.cancelIfNeeded()
    }
}

/// Concurrency invariant (`@unchecked Sendable`):
/// - Immutable hardware handles (`stream`, `proxy`, `bridge`, `analyzer`) plus lock-guarded
///   lifecycle state (`isStopped`, `signalContinuation`, child task handles) ensure idempotent
///   teardown across stop, cancellation, and failure paths.
private final class LiveAudioCaptureSession: AudioCaptureSession, @unchecked Sendable {
    private struct State {
        var isStopped: Bool = false
        var signalContinuation: AsyncStream<LiveTranscriptSignal>.Continuation?
        var bridgeTask: Task<Void, Never>?
        var resultsTask: Task<Void, Never>?
    }

    let signals: AsyncStream<LiveTranscriptSignal>

    private let stream: SCStream
    private let proxy: ScreenCaptureAudioOutputProxy
    private let bridge: AudioInputBridge
    private let analyzerTeardown: AnalyzerTeardownOwner
    private let stopRelay: CaptureSessionStopRelay<LiveAudioCaptureSession>
    private let lock: OSAllocatedUnfairLock<State>

    init(
        stream: SCStream,
        proxy: ScreenCaptureAudioOutputProxy,
        bridge: AudioInputBridge,
        analyzerTeardown: AnalyzerTeardownOwner,
        stopRelay: CaptureSessionStopRelay<LiveAudioCaptureSession>,
        signals: AsyncStream<LiveTranscriptSignal>,
        signalContinuation: AsyncStream<LiveTranscriptSignal>.Continuation
    ) {
        self.stream = stream
        self.proxy = proxy
        self.bridge = bridge
        self.analyzerTeardown = analyzerTeardown
        self.stopRelay = stopRelay
        self.signals = signals
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                isStopped: false,
                signalContinuation: signalContinuation,
                bridgeTask: nil,
                resultsTask: nil
            )
        )
    }

    deinit {
        stopRelay.detach()
    }

    func attachTasks(
        bridgeTask: Task<Void, Never>,
        resultsTask: Task<Void, Never>
    ) {
        let alreadyStopped: Bool = lock.withLock { state in
            if state.isStopped {
                return true
            }
            state.bridgeTask = bridgeTask
            state.resultsTask = resultsTask
            return false
        }
        if alreadyStopped {
            bridgeTask.cancel()
            resultsTask.cancel()
        }
    }

    func emitSignal(_ signal: LiveTranscriptSignal) {
        let continuation: AsyncStream<LiveTranscriptSignal>.Continuation? = lock.withLock { state in
            guard !state.isStopped else { return nil }
            return state.signalContinuation
        }
        continuation?.yield(signal)
    }

    func stop() async {
        let snapshot: (
            shouldTearDown: Bool,
            continuation: AsyncStream<LiveTranscriptSignal>.Continuation?,
            bridgeTask: Task<Void, Never>?,
            resultsTask: Task<Void, Never>?
        ) = lock.withLock { state in
            guard !state.isStopped else {
                return (false, nil, nil, nil)
            }
            state.isStopped = true
            let cont = state.signalContinuation
            let bTask = state.bridgeTask
            let rTask = state.resultsTask
            state.signalContinuation = nil
            state.bridgeTask = nil
            state.resultsTask = nil
            return (true, cont, bTask, rTask)
        }

        guard snapshot.shouldTearDown else {
            stopRelay.detach()
            return
        }

        // 0. Detach stream stop relay immediately so no late delegate callback retains or fires into this session.
        stopRelay.detach()

        // 1. Stop ScreenCaptureKit delivery and detach audio-only output.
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

        // 2. Close AudioInputBridge to finish AnalyzerInput stream and discard buffers/converter.
        bridge.close()

        // 3. Cancel and finish SpeechAnalyzer work once via the shared teardown owner.
        await analyzerTeardown.cancelIfNeeded()

        // 4. Cancel and drain internal forwarding tasks.
        snapshot.bridgeTask?.cancel()
        snapshot.resultsTask?.cancel()
        if let bridgeTask = snapshot.bridgeTask {
            await bridgeTask.value
        }
        if let resultsTask = snapshot.resultsTask {
            await resultsTask.value
        }

        // 5. Finish consumer signal stream once.
        snapshot.continuation?.finish()
    }
}

private struct LiveAudioPipelineBackend: AudioPipelineBackend {
    private static let japaneseLocaleIdentifier = "ja-JP"
    private static let zoomBundleIdentifier = "us.zoom.xos"
    private static let speechUsageDescriptionKey = "NSSpeechRecognitionUsageDescription"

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

    func checkSpeechPermission() async -> AudioPermissionCheckResult {
        // On macOS 26, SpeechAnalyzer / SpeechTranscriber runs on-device without requiring
        // legacy SFSpeechRecognizer TCC authorization unless Info.plist declares speech usage.
        guard Bundle.main.object(forInfoDictionaryKey: Self.speechUsageDescriptionKey) != nil else {
            return .granted
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return .granted
        case .notDetermined:
            return .needsPrompt
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .denied
        }
    }

    func requestSpeechPermission() async -> Bool {
        guard Bundle.main.object(forInfoDictionaryKey: Self.speechUsageDescriptionKey) != nil else {
            return true
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    func prepareTranscriptionAndAssets(
        generation: UInt64,
        onStatus: @escaping @Sendable (AudioStatus) -> Void
    ) async throws -> any PreparedTranscriptionContext {
        guard SpeechTranscriber.isAvailable else {
            throw AudioFailure.unsupportedLocale
        }

        let targetLocale = Locale(identifier: Self.japaneseLocaleIdentifier)
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: targetLocale) else {
            throw AudioFailure.unsupportedLocale
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            preset: .timeIndexedProgressiveTranscription
        )

        let inventoryStatus = await AssetInventory.status(forModules: [transcriber])
        switch inventoryStatus {
        case .installed:
            break
        case .unsupported:
            throw AudioFailure.unsupportedLocale
        case .supported, .downloading:
            onStatus(.needsAssets)
            let installationRequest: AssetInstallationRequest?
            do {
                installationRequest = try await AssetInventory.assetInstallationRequest(
                    supporting: [transcriber]
                )
            } catch is CancellationError {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw AudioFailure.assets
            } catch {
                throw AudioFailure.assets
            }

            if let installationRequest {
                let progress = installationRequest.progress
                let observation = progress.observe(
                    \.fractionCompleted,
                    options: [.initial, .new]
                ) { observedProgress, _ in
                    onStatus(.downloading(fraction: Self.normalizedFraction(observedProgress)))
                }
                defer {
                    observation.invalidate()
                }

                do {
                    try await installationRequest.downloadAndInstall()
                } catch is CancellationError {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    throw AudioFailure.assets
                } catch {
                    throw AudioFailure.assets
                }
            }

            let postInstallStatus = await AssetInventory.status(forModules: [transcriber])
            guard postInstallStatus == .installed else {
                throw AudioFailure.assets
            }
        @unknown default:
            throw AudioFailure.assets
        }

        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        ) else {
            throw AudioFailure.assets
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
        } catch is CancellationError {
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AudioFailure.analysis
        } catch {
            await analyzer.cancelAndFinishNow()
            throw AudioFailure.analysis
        }

        let analyzerTeardown = AnalyzerTeardownOwner {
            await analyzer.cancelAndFinishNow()
        }
        return LivePreparedTranscriptionContext(
            transcriber: transcriber,
            analyzer: analyzer,
            analyzerFormat: analyzerFormat,
            analyzerTeardown: analyzerTeardown
        )
    }

    func startCaptureSession(
        generation: UInt64,
        prepared: any PreparedTranscriptionContext
    ) async throws -> any AudioCaptureSession {
        guard let context = prepared as? LivePreparedTranscriptionContext else {
            throw AudioFailure.analysis
        }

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
        // excludesCurrentProcessAudio = true. Request 48 kHz stereo where supported.
        // Never register .screen or .microphone stream outputs.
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
            targetFormat: context.analyzerFormat
        )

        let (signalStream, signalContinuation) = AsyncStream.makeStream(
            of: LiveTranscriptSignal.self,
            bufferingPolicy: .unbounded
        )

        let stopRelay = CaptureSessionStopRelay<LiveAudioCaptureSession>()
        let proxy = ScreenCaptureAudioOutputProxy(
            generation: generation,
            bridge: bridge,
            onStreamStopped: { _, failure in
                stopRelay.currentTarget()?.emitSignal(.failure(failure))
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
            signalContinuation.finish()
            throw AudioFailure.capture
        }

        let session = LiveAudioCaptureSession(
            stream: stream,
            proxy: proxy,
            bridge: bridge,
            analyzerTeardown: context.analyzerTeardown,
            stopRelay: stopRelay,
            signals: signalStream,
            signalContinuation: signalContinuation
        )
        stopRelay.attach(session)

        do {
            try await context.analyzer.start(inputSequence: bridge.analyzerInputs)
        } catch is CancellationError {
            await session.stop()
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AudioFailure.analysis
        } catch {
            await session.stop()
            throw AudioFailure.analysis
        }

        let bridgeTask = Task<Void, Never> { [weak session] in
            for await event in bridge.events {
                if Task.isCancelled { return }
                switch event {
                case .activity(let range, let isSpeechActive, let observedAt):
                    session?.emitSignal(
                        .activity(
                            range: range,
                            isSpeechActive: isSpeechActive,
                            observedAt: observedAt
                        )
                    )
                case .failure(let failure):
                    session?.emitSignal(.failure(failure))
                    return
                }
            }
            if !Task.isCancelled {
                session?.emitSignal(.endedUnexpectedly)
            }
        }

        let resultsTask = Task<Void, Never> { [weak session] in
            do {
                for try await result in context.transcriber.results {
                    if Task.isCancelled { return }
                    let segment = TranscriptSegment(
                        text: String(result.text.characters),
                        range: Self.makeDurationRange(from: result.range)
                    )
                    if result.isFinal {
                        session?.emitSignal(.final(segment))
                    } else {
                        session?.emitSignal(.volatile(segment))
                    }
                }
                if !Task.isCancelled {
                    session?.emitSignal(.endedUnexpectedly)
                }
            } catch is CancellationError {
                if !Task.isCancelled {
                    session?.emitSignal(.failure(.analysis))
                }
                return
            } catch {
                if !Task.isCancelled {
                    session?.emitSignal(.failure(.analysis))
                }
            }
        }

        session.attachTasks(bridgeTask: bridgeTask, resultsTask: resultsTask)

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

    private static func normalizedFraction(_ progress: Progress) -> Double? {
        guard !progress.isIndeterminate, progress.totalUnitCount > 0 else {
            return nil
        }
        let value = progress.fractionCompleted
        guard value.isFinite else {
            return nil
        }
        return min(max(value, 0.0), 1.0)
    }

    private static func makeDurationRange(from timeRange: CMTimeRange) -> Range<Duration> {
        let startSeconds: Double
        if timeRange.start.isValid, timeRange.start.isNumeric {
            startSeconds = max(0.0, timeRange.start.seconds)
        } else {
            startSeconds = 0.0
        }

        let durationSeconds: Double
        if timeRange.duration.isValid, timeRange.duration.isNumeric {
            durationSeconds = max(0.0, timeRange.duration.seconds)
        } else {
            durationSeconds = 0.0
        }

        let start = Duration.seconds(startSeconds)
        let end = Duration.seconds(startSeconds + durationSeconds)
        return start..<end
    }
}
