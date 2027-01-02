import AVFoundation
import CoreMedia
import Foundation
import NoteCore
import os
import Speech

/// Single-shot teardown owner ensuring `SpeechAnalyzer.cancelAndFinishNow()` runs at most once.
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

/// Apple SpeechAnalyzer + SpeechTranscriber implementation of `STTProvider`.
/// Owns Apple-specific permission, `AssetInventory`, analyzer format negotiation, and result streaming.
struct AppleSTTProvider: STTProvider {
    private enum SpeechPermissionCheckResult {
        case granted
        case needsPrompt
        case denied
    }

    private static let speechUsageDescriptionKey = "NSSpeechRecognitionUsageDescription"

    let id: STTProviderID = .apple
    let displayName: String = "Apple Speech"
    let maxBufferedInputs: Int

    init(maxBufferedInputs: Int = 64) {
        self.maxBufferedInputs = max(1, maxBufferedInputs)
    }

    func readiness(for localeIdentifier: String) async -> STTReadiness {
        switch checkSpeechPermission() {
        case .granted:
            break
        case .needsPrompt:
            return .needsPermission(.speech)
        case .denied:
            return .permissionDenied(.speech)
        }

        guard SpeechTranscriber.isAvailable else {
            return .unsupportedLocale
        }

        let targetLocale = Locale(identifier: localeIdentifier)
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: targetLocale) else {
            return .unsupportedLocale
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            preset: .timeIndexedProgressiveTranscription
        )

        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            return .ready
        case .unsupported:
            return .unsupportedLocale
        case .supported:
            return .assetsMissing
        case .downloading:
            return .downloading(fraction: nil)
        @unknown default:
            return .assetsInvalid(reason: "Unknown Apple Speech asset inventory state.")
        }
    }

    func requestPermissionIfNeeded(for localeIdentifier: String) async -> Bool {
        guard Bundle.main.object(forInfoDictionaryKey: Self.speechUsageDescriptionKey) != nil else {
            return true
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    func installAssets(
        for localeIdentifier: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard SpeechTranscriber.isAvailable else {
            throw STTProviderError.unsupportedLocale
        }

        let targetLocale = Locale(identifier: localeIdentifier)
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: targetLocale) else {
            throw STTProviderError.unsupportedLocale
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            preset: .timeIndexedProgressiveTranscription
        )

        let inventoryStatus = await AssetInventory.status(forModules: [transcriber])
        switch inventoryStatus {
        case .installed:
            return
        case .unsupported:
            throw STTProviderError.unsupportedLocale
        case .supported, .downloading:
            let installationRequest: AssetInstallationRequest?
            do {
                installationRequest = try await AssetInventory.assetInstallationRequest(
                    supporting: [transcriber]
                )
            } catch is CancellationError {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw STTProviderError.assetsMissing
            } catch {
                throw STTProviderError.assetsMissing
            }

            if let installationRequest {
                let progress = installationRequest.progress
                let observation = progress.observe(
                    \.fractionCompleted,
                    options: [.initial, .new]
                ) { observedProgress, _ in
                    onProgress(Self.normalizedFraction(observedProgress))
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
                    throw STTProviderError.assetsMissing
                } catch {
                    throw STTProviderError.assetsMissing
                }
            }

            let postInstallStatus = await AssetInventory.status(forModules: [transcriber])
            guard postInstallStatus == .installed else {
                throw STTProviderError.assetsMissing
            }
        @unknown default:
            throw STTProviderError.assetsInvalid(reason: "Unknown Apple Speech asset inventory state.")
        }
    }

    func createSession(
        generation: UInt64,
        localeIdentifier: String
    ) async throws -> any STTSession {
        let currentReadiness = await readiness(for: localeIdentifier)
        switch currentReadiness {
        case .ready:
            break
        case .needsPermission(let permission), .permissionDenied(let permission):
            throw STTProviderError.permissionDenied(permission)
        case .unsupportedLocale:
            throw STTProviderError.unsupportedLocale
        case .assetsMissing, .downloading:
            throw STTProviderError.assetsMissing
        case .assetsInvalid(let reason):
            throw STTProviderError.assetsInvalid(reason: reason)
        }

        guard SpeechTranscriber.isAvailable else {
            throw STTProviderError.unsupportedLocale
        }

        let targetLocale = Locale(identifier: localeIdentifier)
        guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: targetLocale) else {
            throw STTProviderError.unsupportedLocale
        }

        let transcriber = SpeechTranscriber(
            locale: supportedLocale,
            preset: .timeIndexedProgressiveTranscription
        )

        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        ) else {
            throw STTProviderError.assetsMissing
        }

        guard let requiredPCMFormat = analyzerFormat.sttPCMFormat else {
            throw STTProviderError.invalidAudioFormat
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
        } catch is CancellationError {
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled {
                throw CancellationError()
            }
            throw STTProviderError.initializationFailed(reason: "SpeechAnalyzer preparation cancelled.")
        } catch {
            await analyzer.cancelAndFinishNow()
            throw STTProviderError.initializationFailed(reason: "SpeechAnalyzer preparation failed.")
        }

        let (inputStream, inputContinuation) = AsyncStream.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .bufferingOldest(maxBufferedInputs)
        )

        do {
            try await analyzer.start(inputSequence: inputStream)
        } catch is CancellationError {
            inputContinuation.finish()
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled {
                throw CancellationError()
            }
            throw STTProviderError.initializationFailed(reason: "SpeechAnalyzer start cancelled.")
        } catch {
            inputContinuation.finish()
            await analyzer.cancelAndFinishNow()
            throw STTProviderError.initializationFailed(reason: "SpeechAnalyzer failed to start.")
        }

        let teardown = AnalyzerTeardownOwner {
            await analyzer.cancelAndFinishNow()
        }

        return AppleSTTSession(
            generation: generation,
            requiredPCMFormat: requiredPCMFormat,
            analyzerFormat: analyzerFormat,
            transcriber: transcriber,
            analyzer: analyzer,
            teardown: teardown,
            inputContinuation: inputContinuation
        )
    }

    // MARK: - Private Helpers

    private func checkSpeechPermission() -> SpeechPermissionCheckResult {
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
}

/// Active generation-scoped `STTSession` backed by Apple `SpeechAnalyzer` + `SpeechTranscriber`.
///
/// Concurrency invariant (`@unchecked Sendable`):
/// - Mutable lifecycle state (`phase`, `inputContinuation`, `eventContinuation`, `resultsTask`)
///   is exclusively guarded by `lock`.
/// - `SpeechAnalyzer` teardown is idempotently executed via `AnalyzerTeardownOwner`.
final class AppleSTTSession: STTSession, @unchecked Sendable {
    private enum LifecyclePhase {
        case active
        case finishing
        case closed
    }

    private struct State {
        var phase: LifecyclePhase = .active
        var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
        var eventContinuation: BoundedTranscriptQueue<STTTranscriptEvent>?
        var resultsTask: Task<Void, Never>?
    }

    let providerID: STTProviderID = .apple
    let generation: UInt64
    let requiredPCMFormat: STTPCMFormat
    let events: AsyncThrowingStream<STTTranscriptEvent, Error>

    private let analyzerFormat: AVAudioFormat
    private let analyzer: SpeechAnalyzer
    private let teardown: AnalyzerTeardownOwner
    private let lock: OSAllocatedUnfairLock<State>

    init(
        generation: UInt64,
        requiredPCMFormat: STTPCMFormat,
        analyzerFormat: AVAudioFormat,
        transcriber: SpeechTranscriber,
        analyzer: SpeechAnalyzer,
        teardown: AnalyzerTeardownOwner,
        inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    ) {
        self.generation = generation
        self.requiredPCMFormat = requiredPCMFormat
        self.analyzerFormat = analyzerFormat
        self.analyzer = analyzer
        self.teardown = teardown

        let eventContinuation = BoundedTranscriptQueue<STTTranscriptEvent>()
        self.events = eventContinuation.events
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                phase: .active,
                inputContinuation: inputContinuation,
                eventContinuation: eventContinuation,
                resultsTask: nil
            )
        )

        let task = Task<Void, Never> { [weak self] in
            var currentSegmentID: UInt64 = 1
            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { return }
                    let range = Self.makeDurationRange(from: result.range)
                    let text = String(result.text.characters)
                    let segmentID = currentSegmentID
                    if result.isFinal {
                        currentSegmentID &+= 1
                    }
                    let event = STTTranscriptEvent(
                        generation: generation,
                        segmentID: segmentID,
                        range: range,
                        text: text,
                        isFinal: result.isFinal
                    )
                    self?.yieldEvent(event)
                }
                self?.finishEvents(throwing: nil)
            } catch is CancellationError {
                self?.finishEvents(throwing: nil)
            } catch {
                self?.finishEvents(
                    throwing: STTProviderError.runtimeFailure(reason: "Apple SpeechAnalyzer stream failed.")
                )
            }
        }

        lock.withLock { state in
            if state.phase == .closed {
                task.cancel()
            } else {
                state.resultsTask = task
            }
        }
    }

    func append(_ chunk: STTPCMChunk) async throws {
        guard chunk.generation == generation else {
            throw STTProviderError.generationMismatch(expected: generation, actual: chunk.generation)
        }
        guard chunk.format == requiredPCMFormat, chunk.hasValidByteCount else {
            throw STTProviderError.invalidAudioFormat
        }

        let continuation: AsyncStream<AnalyzerInput>.Continuation? = lock.withLock { state in
            guard state.phase == .active else { return nil }
            return state.inputContinuation
        }
        guard let continuation else {
            return
        }

        guard let pcmBuffer = chunk.makeAVAudioPCMBuffer(format: analyzerFormat) else {
            throw STTProviderError.invalidAudioFormat
        }

        let sampleRate = max(1.0, analyzerFormat.sampleRate)
        let timescale = CMTimeScale(max(1, Int32(sampleRate.rounded())))
        let startSeconds = Self.seconds(from: chunk.streamTime)
        let startFrames = CMTimeValue((startSeconds * sampleRate).rounded())
        let bufferStartTime = CMTime(value: max(0, startFrames), timescale: timescale)

        let input = AnalyzerInput(buffer: pcmBuffer, bufferStartTime: bufferStartTime)
        switch continuation.yield(input) {
        case .enqueued:
            return
        case .dropped:
            throw STTProviderError.runtimeFailure(reason: "Apple SpeechAnalyzer input queue overflow.")
        case .terminated:
            return
        }
    }

    func finish() async throws {
        let snapshot: (
            shouldFinish: Bool,
            inputContinuation: AsyncStream<AnalyzerInput>.Continuation?,
            resultsTask: Task<Void, Never>?
        ) = lock.withLock { state in
            guard state.phase == .active else {
                return (false, nil, state.resultsTask)
            }
            state.phase = .finishing
            let input = state.inputContinuation
            state.inputContinuation = nil
            return (true, input, state.resultsTask)
        }

        guard snapshot.shouldFinish else {
            return
        }

        snapshot.inputContinuation?.finish()

        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch is CancellationError {
            await cancel()
            throw CancellationError()
        } catch {
            await cancel()
            throw STTProviderError.runtimeFailure(reason: "Apple SpeechAnalyzer finalization failed.")
        }

        if let resultsTask = snapshot.resultsTask {
            await resultsTask.value
        }

        let eventContinuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lock.withLock { state in
            state.phase = .closed
            state.resultsTask = nil
            let cont = state.eventContinuation
            state.eventContinuation = nil
            return cont
        }
        eventContinuation?.finish()
    }

    func cancel() async {
        let snapshot: (
            shouldCancel: Bool,
            inputContinuation: AsyncStream<AnalyzerInput>.Continuation?,
            eventContinuation: BoundedTranscriptQueue<STTTranscriptEvent>?,
            resultsTask: Task<Void, Never>?
        ) = lock.withLock { state in
            guard state.phase != .closed else {
                return (false, nil, nil, nil)
            }
            state.phase = .closed
            let input = state.inputContinuation
            let events = state.eventContinuation
            let task = state.resultsTask
            state.inputContinuation = nil
            state.eventContinuation = nil
            state.resultsTask = nil
            return (true, input, events, task)
        }

        guard snapshot.shouldCancel else {
            return
        }

        snapshot.inputContinuation?.finish()
        await teardown.cancelIfNeeded()
        snapshot.resultsTask?.cancel()
        if let resultsTask = snapshot.resultsTask {
            await resultsTask.value
        }
        snapshot.eventContinuation?.finish()
    }

    // MARK: - Private Helpers

    private func yieldEvent(_ event: STTTranscriptEvent) {
        let continuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lock.withLock { state in
            guard state.phase != .closed else { return nil }
            return state.eventContinuation
        }
        if continuation?.yield(event, previewID: event.isFinal ? nil : event.segmentID) == false {
            continuation?.finish(throwing: STTProviderError.discontinuity)
        }
    }

    private func finishEvents(throwing error: (any Error)?) {
        let continuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lock.withLock { state in
            let cont = state.eventContinuation
            state.eventContinuation = nil
            return cont
        }
        if let error {
            continuation?.finish(throwing: error)
        } else {
            continuation?.finish()
        }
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

        let startMicros = Int64((startSeconds * 1_000_000.0).rounded())
        let endMicros = Int64(((startSeconds + durationSeconds) * 1_000_000.0).rounded())
        return Duration.microseconds(max(0, startMicros))..<Duration.microseconds(max(startMicros, endMicros))
    }

    private static func seconds(from duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000.0)
    }
}
