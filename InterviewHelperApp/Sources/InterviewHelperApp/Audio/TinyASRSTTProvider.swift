import Foundation
import NoteCore
import os

/// On-device tinyASR (Japanese, experimental) `STTProvider`.
///
/// Design invariants:
/// - Requests 16 kHz mono `float32` PCM (`STTPCMFormat.tinyASR16kMonoFloat32`).
/// - Never requests Apple Speech permission and never initiates implicit downloads on `createSession`.
/// - Confines all native `tinyasr_models` / `tinyasr_session` handles to a dedicated off-main-actor
///   serial worker queue per generation.
struct TinyASRSTTProvider: STTProvider {
    let id: STTProviderID = .tinyASR
    let displayName: String = "tinyASR (Japanese, experimental)"

    private let assetLocator: any TinyASRAssetLocator
    private let nativeLibrary: any TinyASRNativeLibrary
    private let configuration: TinyASRNativeConfiguration

    init(
        assetLocator: any TinyASRAssetLocator = FileSystemTinyASRAssetLocator(),
        nativeLibrary: any TinyASRNativeLibrary = CTinyASRNativeLibrary(),
        configuration: TinyASRNativeConfiguration = TinyASRNativeConfiguration()
    ) {
        self.assetLocator = assetLocator
        self.nativeLibrary = nativeLibrary
        self.configuration = configuration
    }

    func readiness(for localeIdentifier: String) async -> STTReadiness {
        guard TinyASRLocaleNormalizer.japaneseLanguageCode(for: localeIdentifier) != nil else {
            return .unsupportedLocale
        }
        guard nativeLibrary.isLinked else {
            return .assetsInvalid(reason: "tinyASR native runtime is unavailable in this build.")
        }
        guard nativeLibrary.apiVersion() == TinyASRContractVersion.expectedAPIVersion else {
            return .assetsInvalid(
                reason: "tinyASR ABI version mismatch (expected v\(TinyASRContractVersion.expectedAPIVersion))."
            )
        }

        switch await assetLocator.availability(for: localeIdentifier) {
        case .ready:
            return .ready
        case .missing:
            return .assetsMissing
        case .invalid(let reason):
            return .assetsInvalid(reason: reason)
        case .downloading(let fraction):
            return .downloading(fraction: fraction)
        }
    }

    func requestPermissionIfNeeded(for localeIdentifier: String) async -> Bool {
        // tinyASR runs strictly locally without Apple Speech Recognition TCC permission.
        true
    }

    func installAssets(
        for localeIdentifier: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard TinyASRLocaleNormalizer.japaneseLanguageCode(for: localeIdentifier) != nil else {
            throw STTProviderError.unsupportedLocale
        }
        try await assetLocator.installAssets(for: localeIdentifier, onProgress: onProgress)
    }

    func createSession(
        generation: UInt64,
        localeIdentifier: String
    ) async throws -> any STTSession {
        guard let languageCode = TinyASRLocaleNormalizer.japaneseLanguageCode(for: localeIdentifier) else {
            throw STTProviderError.unsupportedLocale
        }
        guard nativeLibrary.isLinked else {
            throw STTProviderError.initializationFailed(
                reason: "tinyASR native runtime is unavailable in this build."
            )
        }
        let actualVersion = nativeLibrary.apiVersion()
        guard actualVersion == TinyASRContractVersion.expectedAPIVersion else {
            throw STTProviderError.initializationFailed(
                reason: "tinyASR ABI version mismatch: expected \(TinyASRContractVersion.expectedAPIVersion), got \(actualVersion)."
            )
        }

        let assetPaths: TinyASRAssetPaths
        switch await assetLocator.availability(for: localeIdentifier) {
        case .ready(let paths):
            assetPaths = paths
        case .missing, .downloading:
            throw STTProviderError.assetsMissing
        case .invalid(let reason):
            throw STTProviderError.assetsInvalid(reason: reason)
        }

        return try await TinyASRSTTSession.create(
            generation: generation,
            languageCode: languageCode,
            assetPaths: assetPaths,
            nativeLibrary: nativeLibrary,
            configuration: configuration
        )
    }
}

// MARK: - Dedicated Off-Main-Actor Worker Session

/// Generation-scoped `STTSession` backed by tinyASR on a dedicated serial worker queue.
///
/// Concurrency invariant (`@unchecked Sendable`):
/// - `workerState` (holding `TinyASRNativeModels`, `TinyASRNativeSession`, `TinyASRTranscriptMapper`,
///   and stream-relative timing state) is created, mutated, and destroyed EXCLUSIVELY on `workerQueue`.
/// - `lifecycleLock` guards cross-thread lifecycle phase, queued-chunk bound, and event continuation.
/// - `destroyNativeHandlesOnWorker()` always destroys the session handle strictly before the models handle.
final class TinyASRSTTSession: STTSession, @unchecked Sendable {
    private enum LifecyclePhase {
        case active
        case finishing
        case cancelled
        case closed
    }

    private struct LifecycleState {
        var phase: LifecyclePhase = .active
        var queuedChunks: Int = 0
        var eventContinuation: BoundedTranscriptQueue<STTTranscriptEvent>?
    }

    /// Confined strictly to `workerQueue`.
    private final class WorkerState {
        var models: (any TinyASRNativeModels)?
        var session: (any TinyASRNativeSession)?
        var mapper: TinyASRTranscriptMapper
        var nextStreamTime: Duration?

        init(
            generation: UInt64,
            models: any TinyASRNativeModels,
            session: any TinyASRNativeSession
        ) {
            self.models = models
            self.session = session
            self.mapper = TinyASRTranscriptMapper(generation: generation)
        }

        func destroyHandles() {
            // Session must always be freed strictly before its owning models handle.
            session?.destroy()
            session = nil
            models?.destroy()
            models = nil
        }

        deinit {
            destroyHandles()
        }
    }

    let providerID: STTProviderID = .tinyASR
    let generation: UInt64
    let requiredPCMFormat: STTPCMFormat = TinyASRContractVersion.requiredPCMFormat
    let events: AsyncThrowingStream<STTTranscriptEvent, Error>

    private let workerQueue: DispatchQueue
    private let configuration: TinyASRNativeConfiguration
    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>
    private let workerState: WorkerState

    private init(
        generation: UInt64,
        workerQueue: DispatchQueue,
        configuration: TinyASRNativeConfiguration,
        workerState: WorkerState
    ) {
        self.generation = generation
        self.workerQueue = workerQueue
        self.configuration = configuration
        self.workerState = workerState

        let continuation = BoundedTranscriptQueue<STTTranscriptEvent>()
        self.events = continuation.events
        self.lifecycleLock = OSAllocatedUnfairLock(
            initialState: LifecycleState(
                phase: .active,
                queuedChunks: 0,
                eventContinuation: continuation
            )
        )
    }

    static func create(
        generation: UInt64,
        languageCode: String,
        assetPaths: TinyASRAssetPaths,
        nativeLibrary: any TinyASRNativeLibrary,
        configuration: TinyASRNativeConfiguration
    ) async throws -> TinyASRSTTSession {
        let workerQueue = DispatchQueue(
            label: "com.rizkydarm.InterviewNoteHelper.tinyasr.worker.\(generation)",
            qos: .userInitiated
        )

        let createdSession: TinyASRSTTSession = try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
                do {
                    let models = try nativeLibrary.loadModels(
                        asrPath: assetPaths.asrModelURL.path,
                        vadPath: assetPaths.vadModelURL.path,
                        threadCount: configuration.threadCount
                    )

                    let supported = models.supportedLanguages
                    if !supported.isEmpty,
                       !supported.contains(where: { $0.caseInsensitiveCompare(languageCode) == .orderedSame })
                    {
                        models.destroy()
                        throw STTProviderError.unsupportedLocale
                    }

                    let nativeSession: any TinyASRNativeSession
                    do {
                        nativeSession = try models.createSession(
                            languageCode: languageCode,
                            beamWidth: configuration.beamWidth,
                            lowCPU: configuration.lowCPU
                        )
                    } catch {
                        models.destroy()
                        throw error
                    }

                    let state = WorkerState(
                        generation: generation,
                        models: models,
                        session: nativeSession
                    )
                    let wrapper = TinyASRSTTSession(
                        generation: generation,
                        workerQueue: workerQueue,
                        configuration: configuration,
                        workerState: state
                    )
                    continuation.resume(returning: wrapper)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        if Task.isCancelled {
            await createdSession.cancel()
            throw CancellationError()
        }

        return createdSession
    }

    func append(_ chunk: STTPCMChunk) async throws {
        guard chunk.generation == generation else {
            throw STTProviderError.generationMismatch(expected: generation, actual: chunk.generation)
        }
        guard chunk.format == requiredPCMFormat,
              let samples = chunk.monoFloat32Samples()
        else {
            throw STTProviderError.invalidAudioFormat
        }
        guard !samples.isEmpty else {
            return
        }

        enum Admission {
            case admitted
            case ignoredClosed
            case overflow
        }

        let admission: Admission = lifecycleLock.withLock { state in
            guard state.phase == .active else {
                return .ignoredClosed
            }
            if state.queuedChunks >= configuration.maxQueuedChunks {
                return .overflow
            }
            state.queuedChunks += 1
            return .admitted
        }

        switch admission {
        case .ignoredClosed:
            return
        case .overflow:
            let overflowError = STTProviderError.runtimeFailure(
                reason: "tinyASR decoder PCM queue overflow (\(configuration.maxQueuedChunks) chunks)."
            )
            await failAndClose(throwing: overflowError)
            throw overflowError
        case .admitted:
            break
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            workerQueue.async {
                defer {
                    self.lifecycleLock.withLock { state in
                        state.queuedChunks = max(0, state.queuedChunks - 1)
                    }
                }

                guard self.shouldContinueDecoding else {
                    continuation.resume(returning: ())
                    return
                }

                guard let nativeSession = self.workerState.session else {
                    continuation.resume(returning: ())
                    return
                }

                do {
                    if let expected = self.workerState.nextStreamTime {
                        let delta = chunk.streamTime - expected
                        guard delta >= .microseconds(-1), delta <= .microseconds(1) else {
                            throw STTProviderError.discontinuity
                        }
                    } else {
                        self.workerState.mapper.advanceStreamTimeOffset(to: chunk.streamTime)
                    }
                    self.workerState.nextStreamTime = chunk.streamRange.upperBound
                    let jsonData = try nativeSession.push(samples: samples)
                    guard self.shouldContinueDecoding else {
                        continuation.resume(returning: ())
                        return
                    }
                    let wireEvents = try TinyASREventParser.parse(jsonData: jsonData)
                    let mappedEvents = self.workerState.mapper.ingest(wireEvents)
                    for event in mappedEvents {
                        guard self.shouldContinueDecoding else { break }
                        self.yieldEvent(event)
                    }
                    continuation.resume(returning: ())
                } catch {
                    let wrapped = Self.wrapWorkerError(error)
                    self.workerState.destroyHandles()
                    self.terminateEvents(throwing: wrapped)
                    continuation.resume(throwing: wrapped)
                }
            }
        }
    }

    func finish() async throws {
        let shouldFinish: Bool = lifecycleLock.withLock { state in
            guard state.phase == .active else {
                return false
            }
            state.phase = .finishing
            return true
        }

        guard shouldFinish else {
            // Drain barrier so a concurrent second finish() returns only once worker teardown completes.
            await waitForWorkerBarrier()
            return
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            workerQueue.async {
                defer {
                    self.workerState.destroyHandles()
                }

                let isCancelled: Bool = self.lifecycleLock.withLock { state in
                    state.phase == .cancelled || state.phase == .closed
                }
                guard !isCancelled, let nativeSession = self.workerState.session else {
                    self.terminateEvents(throwing: nil)
                    continuation.resume(returning: ())
                    return
                }

                do {
                    let jsonData = try nativeSession.finish()
                    let wireEvents = try TinyASREventParser.parse(jsonData: jsonData)
                    let mappedEvents = self.workerState.mapper.ingest(wireEvents)
                    for event in mappedEvents {
                        let stillAllowed = self.lifecycleLock.withLock { $0.phase == .finishing }
                        guard stillAllowed else { break }
                        self.yieldEvent(event)
                    }
                    self.terminateEvents(throwing: nil)
                    continuation.resume(returning: ())
                } catch {
                    let wrapped = Self.wrapWorkerError(error)
                    self.terminateEvents(throwing: wrapped)
                    continuation.resume(throwing: wrapped)
                }
            }
        }
    }

    func cancel() async {
        let eventContinuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lifecycleLock.withLock { state in
            guard state.phase != .closed else {
                return nil
            }
            state.phase = .cancelled
            let cont = state.eventContinuation
            state.eventContinuation = nil
            return cont
        }

        eventContinuation?.finish()

        // Wait on the serial worker queue so any in-flight C call returns before freeing handles.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workerQueue.async {
                self.workerState.destroyHandles()
                self.lifecycleLock.withLock { state in
                    state.phase = .closed
                    state.eventContinuation = nil
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Private Helpers

    private var shouldContinueDecoding: Bool {
        lifecycleLock.withLock { $0.phase == .active || $0.phase == .finishing }
    }

    private func yieldEvent(_ event: STTTranscriptEvent) {
        let continuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lifecycleLock.withLock { state in
            guard state.phase == .active || state.phase == .finishing else {
                return nil
            }
            return state.eventContinuation
        }
        if continuation?.yield(event, previewID: event.isFinal ? nil : event.segmentID) == false {
            continuation?.finish(throwing: STTProviderError.discontinuity)
        }
    }

    private func terminateEvents(throwing error: (any Error)?) {
        let continuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lifecycleLock.withLock { state in
            state.phase = .closed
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

    private func failAndClose(throwing error: any Error) async {
        let continuation: BoundedTranscriptQueue<STTTranscriptEvent>? = lifecycleLock.withLock { state in
            guard state.phase != .closed else {
                return nil
            }
            state.phase = .cancelled
            let cont = state.eventContinuation
            state.eventContinuation = nil
            return cont
        }
        continuation?.finish(throwing: error)

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            workerQueue.async {
                self.workerState.destroyHandles()
                self.lifecycleLock.withLock { state in
                    state.phase = .closed
                }
                done.resume()
            }
        }
    }

    private func waitForWorkerBarrier() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            workerQueue.async {
                continuation.resume()
            }
        }
    }

    private static func wrapWorkerError(_ error: any Error) -> STTProviderError {
        if let providerError = error as? STTProviderError {
            return providerError
        }
        if let schemaError = error as? TinyASREventSchemaError {
            return .runtimeFailure(reason: "tinyASR JSON schema validation failed: \(schemaError)")
        }
        return .runtimeFailure(reason: "tinyASR native decoder failure: \(error.localizedDescription)")
    }
}
