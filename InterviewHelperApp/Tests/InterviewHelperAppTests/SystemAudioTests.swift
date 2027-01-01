import AVFoundation
import CoreAudio
import CoreMedia
import CTapInput
import Foundation
import NoteCore
import os
import XCTest
@testable import InterviewHelperApp

private struct GateState: Sendable {
    var resumed = false
    var timerTask: Task<Void, Never>?
}

final class SystemAudioTests: XCTestCase {
    // MARK: - Test Doubles

    private final class FixedAudioClock: AudioPipelineClock, @unchecked Sendable {
        private let lock: OSAllocatedUnfairLock<ContinuousClock.Instant>

        init(now: ContinuousClock.Instant = ContinuousClock().now) {
            self.lock = OSAllocatedUnfairLock(initialState: now)
        }

        var now: ContinuousClock.Instant {
            lock.withLock { $0 }
        }

        func advance(by duration: Duration) {
            lock.withLock { instant in
                instant = instant.advanced(by: duration)
            }
        }
    }

    final class FakeCaptureSession: SystemAudioCaptureSession, @unchecked Sendable {
        let pcmChunks: AsyncStream<STTPCMChunk>
        let events: AsyncStream<AudioBridgeEvent>

        private let chunkContinuation: AsyncStream<STTPCMChunk>.Continuation
        private let eventContinuation: AsyncStream<AudioBridgeEvent>.Continuation
        private let stopGate = OSAllocatedUnfairLock<AsyncStream<Void>?>(initialState: nil)
        private let stopCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)

        init() {
            let (chunks, chunkCont) = AsyncStream.makeStream(
                of: STTPCMChunk.self,
                bufferingPolicy: .unbounded
            )
            let (events, eventCont) = AsyncStream.makeStream(
                of: AudioBridgeEvent.self,
                bufferingPolicy: .unbounded
            )
            self.pcmChunks = chunks
            self.events = events
            self.chunkContinuation = chunkCont
            self.eventContinuation = eventCont
        }

        var stopCount: Int {
            stopCountLock.withLock { $0 }
        }

        func sendChunk(_ chunk: STTPCMChunk) {
            chunkContinuation.yield(chunk)
        }

        func sendEvent(_ event: AudioBridgeEvent) {
            eventContinuation.yield(event)
        }

        func finishPCM() { chunkContinuation.finish() }

        func finishStreams() {
            chunkContinuation.finish()
            eventContinuation.finish()
        }

        func stallStop() -> AsyncStream<Void>.Continuation {
            let (stream, release) = AsyncStream.makeStream(of: Void.self)
            stopGate.withLock { $0 = stream }
            return release
        }

        func stop() async {
            stopCountLock.withLock { $0 += 1 }
            if let gate = stopGate.withLock({ $0 }) {
                for await _ in gate { break }
            }
            chunkContinuation.finish()
            eventContinuation.finish()
        }
    }

    final class MockCaptureBackend: SystemAudioCaptureBackend, @unchecked Sendable {
        struct State {
            var systemPermission: AudioPermissionCheckResult = .granted
            var systemRequestGranted: Bool = true
            var startFailure: AudioFailure?
            var startError: (any Error)?
            var startGate: AsyncStream<Void>?
            var checkCount = 0
            var requestCount = 0
            var sessionsByGeneration: [UInt64: FakeCaptureSession] = [:]
            var requestedFormats: [UInt64: STTPCMFormat] = [:]
            var retainCreatedObjects: Bool = true
            var startCallCount: Int = 0
        }

        private let lock: OSAllocatedUnfairLock<State>

        init(configure: (inout State) -> Void = { _ in }) {
            var initial = State()
            configure(&initial)
            self.lock = OSAllocatedUnfairLock(initialState: initial)
        }

        func update(_ mutate: (inout State) -> Void) {
            lock.withLock { mutate(&$0) }
        }

        func session(for generation: UInt64) -> FakeCaptureSession? {
            lock.withLock { $0.sessionsByGeneration[generation] }
        }

        func requestedFormat(for generation: UInt64) -> STTPCMFormat? {
            lock.withLock { $0.requestedFormats[generation] }
        }

        var startCallCount: Int {
            lock.withLock { $0.startCallCount }
        }

        var checkCount: Int { lock.withLock { $0.checkCount } }
        var requestCount: Int { lock.withLock { $0.requestCount } }

        func checkSystemAudioPermission() async -> AudioPermissionCheckResult {
            lock.withLock {
                $0.checkCount += 1
                return $0.systemPermission
            }
        }

        func requestSystemAudioPermission() async -> Bool {
            lock.withLock {
                $0.requestCount += 1
                return $0.systemRequestGranted
            }
        }

        func startCapture(
            generation: UInt64,
            targetFormat: STTPCMFormat
        ) async throws -> any SystemAudioCaptureSession {
            let (failure, customError, retain, startGate) = lock.withLock {
                $0.requestedFormats[generation] = targetFormat
                return ($0.startFailure, $0.startError, $0.retainCreatedObjects, $0.startGate)
            }
            if let customError {
                throw customError
            }
            if let failure {
                throw failure
            }
            if let startGate {
                await Task.detached {
                    for await _ in startGate { break }
                }.value
            }
            let session = FakeCaptureSession()
            lock.withLock {
                $0.startCallCount += 1
                if retain {
                    $0.sessionsByGeneration[generation] = session
                }
            }
            return session
        }

        func releaseStoredObjects() {
            lock.withLock {
                $0.sessionsByGeneration.removeAll()
            }
        }
    }

    final class FakeSTTSession: STTSession, @unchecked Sendable {
        struct State {
            var cancelCount: Int = 0
            var finishCount: Int = 0
            var receivedChunks: [STTPCMChunk] = []
            var appendError: (any Error)?
        }

        let providerID: STTProviderID
        let generation: UInt64
        let requiredPCMFormat: STTPCMFormat
        let events: AsyncThrowingStream<STTTranscriptEvent, Error>

        private let continuation: AsyncThrowingStream<STTTranscriptEvent, Error>.Continuation
        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        init(
            providerID: STTProviderID,
            generation: UInt64,
            requiredPCMFormat: STTPCMFormat
        ) {
            self.providerID = providerID
            self.generation = generation
            self.requiredPCMFormat = requiredPCMFormat
            let (stream, cont) = AsyncThrowingStream.makeStream(of: STTTranscriptEvent.self)
            self.events = stream
            self.continuation = cont
        }

        var cancelCount: Int { lock.withLock { $0.cancelCount } }
        var receivedChunks: [STTPCMChunk] { lock.withLock { $0.receivedChunks } }

        func setAppendError(_ error: (any Error)?) {
            lock.withLock { $0.appendError = error }
        }

        func send(_ event: STTTranscriptEvent) {
            continuation.yield(event)
        }

        func failEvents(with error: any Error) {
            continuation.finish(throwing: error)
        }

        func finishEvents() {
            continuation.finish()
        }

        func append(_ chunk: STTPCMChunk) async throws {
            let error: (any Error)? = lock.withLock { state in
                state.receivedChunks.append(chunk)
                return state.appendError
            }
            if let error {
                throw error
            }
        }

        func finish() async throws {
            lock.withLock { $0.finishCount += 1 }
            continuation.finish()
        }

        func cancel() async {
            lock.withLock { $0.cancelCount += 1 }
            continuation.finish()
        }
    }

    final class MockSTTProvider: STTProvider, @unchecked Sendable {
        struct State {
            var readiness: STTReadiness = .ready
            var postPermissionReadiness: STTReadiness = .ready
            var permissionRequestGranted: Bool = true
            var permissionRequestCount: Int = 0
            var installFractions: [Double?] = []
            var installError: (any Error)?
            var installCount: Int = 0
            var createError: (any Error)?
            var requiredPCMFormat: STTPCMFormat = .tinyASR16kMonoFloat32
            var sessionsByGeneration: [UInt64: FakeSTTSession] = [:]
            var retainCreatedObjects: Bool = true
        }

        let id: STTProviderID
        let displayName: String
        private let lock: OSAllocatedUnfairLock<State>

        init(
            id: STTProviderID = .apple,
            displayName: String? = nil,
            configure: (inout State) -> Void = { _ in }
        ) {
            self.id = id
            self.displayName = displayName ?? (id == .apple ? "Apple Speech" : "tinyASR")
            var initial = State()
            configure(&initial)
            self.lock = OSAllocatedUnfairLock(initialState: initial)
        }

        func update(_ mutate: (inout State) -> Void) {
            lock.withLock { mutate(&$0) }
        }

        func session(for generation: UInt64) -> FakeSTTSession? {
            lock.withLock { $0.sessionsByGeneration[generation] }
        }

        var permissionRequestCount: Int { lock.withLock { $0.permissionRequestCount } }
        var installCount: Int { lock.withLock { $0.installCount } }

        func releaseStoredObjects() {
            lock.withLock { $0.sessionsByGeneration.removeAll() }
        }

        func readiness(for localeIdentifier: String) async -> STTReadiness {
            lock.withLock { $0.readiness }
        }

        func requestPermissionIfNeeded(for localeIdentifier: String) async -> Bool {
            lock.withLock { state in
                state.permissionRequestCount += 1
                if state.permissionRequestGranted {
                    state.readiness = state.postPermissionReadiness
                } else {
                    state.readiness = .permissionDenied(.speech)
                }
                return state.permissionRequestGranted
            }
        }

        func installAssets(
            for localeIdentifier: String,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws {
            let (fractions, error) = lock.withLock { state -> ([Double?], (any Error)?) in
                state.installCount += 1
                return (state.installFractions, state.installError)
            }
            for fraction in fractions {
                onProgress(fraction)
            }
            if let error {
                throw error
            }
            lock.withLock { $0.readiness = .ready }
        }

        func createSession(
            generation: UInt64,
            localeIdentifier: String
        ) async throws -> any STTSession {
            let (error, format, retain) = lock.withLock {
                ($0.createError, $0.requiredPCMFormat, $0.retainCreatedObjects)
            }
            if let error {
                throw error
            }
            let session = FakeSTTSession(
                providerID: id,
                generation: generation,
                requiredPCMFormat: format
            )
            if retain {
                lock.withLock { $0.sessionsByGeneration[generation] = session }
            }
            return session
        }
    }

    // MARK: - Helpers

    private struct TestTimeoutError: Error, LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    private func withTimeout<T: Sendable>(
        _ timeout: Duration = .seconds(5),
        description: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let state = OSAllocatedUnfairLock(initialState: GateState())
        return try await withCheckedThrowingContinuation { continuation in
            let workTask = Task<Void, Never> {
                let result: Result<T, Error>
                do {
                    result = .success(try await operation())
                } catch {
                    result = .failure(error)
                }
                let action = state.withLock { gate -> (shouldResume: Bool, timer: Task<Void, Never>?) in
                    guard !gate.resumed else { return (false, nil) }
                    gate.resumed = true
                    let timer = gate.timerTask
                    gate.timerTask = nil
                    return (true, timer)
                }
                action.timer?.cancel()
                if action.shouldResume {
                    continuation.resume(with: result)
                }
            }

            let timerTask = Task<Void, Never> {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                let shouldResume: Bool = state.withLock { gate in
                    guard !gate.resumed else { return false }
                    gate.resumed = true
                    gate.timerTask = nil
                    return true
                }
                if shouldResume {
                    workTask.cancel()
                    continuation.resume(
                        throwing: TestTimeoutError(
                            description: "Timed out after \(timeout) waiting for \(description)"
                        )
                    )
                }
            }

            let cancelTimerImmediately: Bool = state.withLock { gate in
                if gate.resumed {
                    return true
                }
                gate.timerTask = timerTask
                return false
            }
            if cancelTimerImmediately {
                timerTask.cancel()
            }
        }
    }

    /// Reads an `AsyncStream` with a hard wall-clock timeout per element so missing events
    /// or teardown deadlocks fail fast instead of hanging CI.
    private final class BoundedStreamReader<Element: Sendable>: @unchecked Sendable {
        private struct State {
            var buffer: [Element] = []
            var isFinished: Bool = false
            var waiterID: UInt64 = 0
            var waiter: CheckedContinuation<Element?, Error>?
            var timerTask: Task<Void, Never>?
        }

        private let lock = OSAllocatedUnfairLock<State>(initialState: State())
        private let pumpTask: Task<Void, Never>

        init(_ stream: AsyncStream<Element>) {
            let lock = self.lock
            self.pumpTask = Task<Void, Never> {
                for await element in stream {
                    let resumed: (CheckedContinuation<Element?, Error>?, Task<Void, Never>?) = lock.withLock { state in
                        if let waiter = state.waiter {
                            state.waiter = nil
                            let timer = state.timerTask
                            state.timerTask = nil
                            return (waiter, timer)
                        }
                        state.buffer.append(element)
                        return (nil, nil)
                    }
                    resumed.1?.cancel()
                    resumed.0?.resume(returning: element)
                }
                let resumed: (CheckedContinuation<Element?, Error>?, Task<Void, Never>?) = lock.withLock { state in
                    state.isFinished = true
                    let waiter = state.waiter
                    let timer = state.timerTask
                    state.waiter = nil
                    state.timerTask = nil
                    return (waiter, timer)
                }
                resumed.1?.cancel()
                resumed.0?.resume(returning: nil)
            }
        }

        deinit {
            pumpTask.cancel()
        }

        func next(
            timeout: Duration = .seconds(5),
            description: String = "stream event"
        ) async throws -> Element? {
            let immediate: (hasResult: Bool, value: Element?) = lock.withLock { state in
                if !state.buffer.isEmpty {
                    return (true, state.buffer.removeFirst())
                }
                if state.isFinished {
                    return (true, nil)
                }
                return (false, nil)
            }
            if immediate.hasResult {
                return immediate.value
            }

            return try await withCheckedThrowingContinuation { continuation in
                let stored: (hasResult: Bool, value: Element?, token: UInt64) = lock.withLock { state in
                    if !state.buffer.isEmpty {
                        return (true, state.buffer.removeFirst(), state.waiterID)
                    }
                    if state.isFinished {
                        return (true, nil, state.waiterID)
                    }
                    state.waiterID &+= 1
                    state.waiter = continuation
                    return (false, nil, state.waiterID)
                }
                if stored.hasResult {
                    continuation.resume(returning: stored.value)
                    return
                }

                let myToken = stored.token
                let timer = Task<Void, Never> { [lock] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    let waiter: CheckedContinuation<Element?, Error>? = lock.withLock { state in
                        guard state.waiterID == myToken, let current = state.waiter else {
                            return nil
                        }
                        state.waiter = nil
                        state.timerTask = nil
                        return current
                    }
                    waiter?.resume(
                        throwing: TestTimeoutError(
                            description: "Timed out after \(timeout) waiting for \(description)"
                        )
                    )
                }

                let shouldCancelTimer: Bool = lock.withLock { state in
                    if state.waiterID != myToken || state.waiter == nil {
                        return true
                    }
                    state.timerTask = timer
                    return false
                }
                if shouldCancelTimer {
                    timer.cancel()
                }
            }
        }

        func collectAll(
            timeout: Duration = .seconds(5),
            description: String = "stream completion"
        ) async throws -> [Element] {
            let deadline = ContinuousClock().now.advanced(by: timeout)
            var collected: [Element] = []
            while true {
                let remaining = ContinuousClock().now.duration(to: deadline)
                guard remaining > .zero else {
                    throw TestTimeoutError(
                        description: "Timed out after \(timeout) waiting for \(description)"
                    )
                }
                guard let element = try await next(timeout: remaining, description: description) else {
                    return collected
                }
                collected.append(element)
            }
        }
    }

    private func collectAllEvents<Element: Sendable>(
        from stream: AsyncStream<Element>,
        timeout: Duration = .seconds(5),
        description: String = "stream completion"
    ) async throws -> [Element] {
        let reader = BoundedStreamReader(stream)
        return try await reader.collectAll(timeout: timeout, description: description)
    }

    private func stopService(
        _ service: SystemAudioService,
        generation: UInt64,
        timeout: Duration = .seconds(5)
    ) async throws {
        try await withTimeout(timeout, description: "service.stop(generation: \(generation))") {
            await service.stop(generation: generation)
        }
    }

    private func makePCMBuffer(
        format: AVAudioFormat,
        frameCount: AVAudioFrameCount,
        amplitude: Float
    ) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        let channels = Int(format.channelCount)
        for ch in 0..<channels {
            let ptr = channelData[ch]
            for i in 0..<Int(frameCount) {
                let phase = Float(i) * 2.0 * Float.pi * 440.0 / Float(format.sampleRate)
                ptr[i] = amplitude * sin(phase)
            }
        }
        return buffer
    }

    // MARK: - SystemAudioService State Transition Tests

    func testHappyPathLifecycleVolatileCoalescingFinalAndQuestionEnd() async throws {
        let origin = ContinuousClock().now
        let clock = FixedAudioClock(now: origin)
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider, clock: clock)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)

        let first = try await reader.next(description: "checking")
        XCTAssertEqual(first, .status(.checking))

        let secondProvider = try await reader.next(description: "active provider")
        XCTAssertEqual(secondProvider, .providerSelected(.apple, fallbackReason: nil))
        let second = try await reader.next(description: "listening")
        XCTAssertEqual(second, .status(.listening))

        let captureSession = try XCTUnwrap(capture.session(for: 1))
        let sttSession = try XCTUnwrap(provider.session(for: 1))

        // Identical volatile previews are coalesced.
        let v1 = TranscriptSegment(text: "月面図書館では", range: Duration.zero..<Duration.seconds(1))
        sttSession.send(STTTranscriptEvent(generation: 1, segmentID: 1, range: v1.range, text: v1.text, isFinal: false))
        sttSession.send(STTTranscriptEvent(generation: 1, segmentID: 1, range: v1.range, text: v1.text, isFinal: false))
        let ev1 = try await reader.next(description: "volatile v1")
        XCTAssertEqual(ev1, .volatile(v1))

        let v2 = TranscriptSegment(text: "月面図書館ではどんな工夫を", range: Duration.zero..<Duration.milliseconds(1500))
        sttSession.send(STTTranscriptEvent(generation: 1, segmentID: 1, range: v2.range, text: v2.text, isFinal: false))

        let ev2 = try await reader.next(description: "volatile v2")
        XCTAssertEqual(ev2, .volatile(v2))

        // Active audio followed by finalized question + 500ms silent audio emits .final then .questionEnd.
        let finalSeg = TranscriptSegment(
            text: "月面図書館ではどんな工夫をしましたか？",
            range: Duration.zero..<Duration.seconds(2)
        )
        let speechEndInstant = origin.advanced(by: .seconds(2))
        let detectedInstant = origin.advanced(by: .milliseconds(2500))

        captureSession.sendEvent(.activity(range: Duration.zero..<Duration.seconds(2), isSpeechActive: true, observedAt: speechEndInstant))
        clock.advance(by: .milliseconds(2100))
        sttSession.send(STTTranscriptEvent(generation: 1, segmentID: 1, range: finalSeg.range, text: finalSeg.text, isFinal: true))
        // Repeated callback for same range must not emit a duplicate final or question.
        sttSession.send(STTTranscriptEvent(generation: 1, segmentID: 1, range: finalSeg.range, text: finalSeg.text, isFinal: true))
        clock.advance(by: .milliseconds(400))
        captureSession.sendEvent(.activity(range: Duration.seconds(2)..<Duration.milliseconds(2500), isSpeechActive: false, observedAt: detectedInstant))

        let finalEvent = try await reader.next(description: "final segment")
        XCTAssertEqual(finalEvent, .final(finalSeg))
        let questionEvent = try await reader.next(description: "questionEnd")
        XCTAssertEqual(
            questionEvent,
            .questionEnd(
                DetectedQuestion(
                    segment: finalSeg,
                    speechEnd: speechEndInstant,
                    detectedEnd: detectedInstant
                )
            )
        )

        try await stopService(service, generation: 2)
        let stopEvent = try await reader.next(description: "stopped")
        XCTAssertEqual(stopEvent, .status(.stopped))
        let endEvent = try await reader.next(description: "stream end")
        XCTAssertNil(endEvent)
        XCTAssertGreaterThanOrEqual(captureSession.stopCount, 1)
        XCTAssertGreaterThanOrEqual(sttSession.cancelCount, 1)
    }

    func testCoreAudioStartupSelectsPrimaryOrFallbackWithProviderFormat() async throws {
        for useCompatibility in [false, true] {
            let tap = MockCaptureBackend {
                $0.systemPermission = .checkedAtStart
                if useCompatibility { $0.startError = CaptureStartupError.unsupportedTapAPI }
            }
            let screen = MockCaptureBackend {
                $0.systemPermission = useCompatibility ? .needsPrompt : .granted
            }
            let provider = MockSTTProvider(id: .apple)
            let service = SystemAudioService(
                captureBackend: tap, screenCaptureFallback: screen, requestCompatibilityConsent: { true }, provider: provider
            )
            let stream = await service.start(generation: 1)
            let reader = BoundedStreamReader(stream)

            let checking = try await reader.next(description: "checking")
            XCTAssertEqual(checking, .status(.checking))
            let tapPermission = try await reader.next(description: "tap authorization")
            XCTAssertEqual(tapPermission, .status(.needsPermission(.systemAudio)))
            if useCompatibility {
                let fallbackPermission = try await reader.next(description: "fallback authorization")
                XCTAssertEqual(fallbackPermission, .status(.needsPermission(.screenCaptureFallback)))
            }
            let selectedProvider = try await reader.next(description: "selected provider")
            XCTAssertEqual(selectedProvider, .providerSelected(.apple, fallbackReason: nil))
            let listening = try await reader.next(description: "listening with selected backend")
            XCTAssertEqual(listening, .status(
                useCompatibility ? .listeningWithScreenCaptureFallback : .listeningWithCoreAudio
            ))
            let format = try XCTUnwrap(provider.session(for: 1)).requiredPCMFormat
            XCTAssertEqual(tap.requestedFormat(for: 1), format)
            XCTAssertEqual(screen.requestedFormat(for: 1), useCompatibility ? format : nil)
            XCTAssertEqual(screen.checkCount, useCompatibility ? 1 : 0)
            XCTAssertEqual(screen.requestCount, useCompatibility ? 1 : 0)
            try await stopService(service, generation: 2)
        }
    }

    func testCaptureStartupReportsPermissionForTheBackendThatDeniedIt() async throws {
        for permission: AudioPermission in [.systemAudio, .screenCaptureFallback] {
            let tap = MockCaptureBackend {
                $0.systemPermission = .checkedAtStart
                if permission == .systemAudio {
                    $0.startFailure = .denied(.systemAudio)
                } else {
                    $0.startError = CaptureStartupError.unsupportedTapAPI
                }
            }
            let screen = MockCaptureBackend { $0.startFailure = .denied(.screenCaptureFallback) }
            let service = SystemAudioService(
                captureBackend: tap, screenCaptureFallback: screen,
                requestCompatibilityConsent: { true }, provider: MockSTTProvider(id: .apple)
            )
            let stream = await service.start(generation: 1)
            let events = try await collectAllEvents(from: stream)
            var expected: [AudioEvent] = [.status(.checking), .status(.needsPermission(.systemAudio))]
            if permission == .screenCaptureFallback {
                expected.append(.status(.needsPermission(.screenCaptureFallback)))
            }
            expected.append(.status(.failed(.denied(permission))))
            XCTAssertEqual(events, expected)
            XCTAssertEqual(screen.requestedFormat(for: 1) != nil, permission == .screenCaptureFallback)
        }
    }

    func testCompatibilityDeclineAndTechnicalTapErrorsNeverTouchScreenCapture() async throws {
        for unsupported in [false, true] {
            let tap = MockCaptureBackend {
                $0.systemPermission = .checkedAtStart
                if unsupported {
                    $0.startError = CaptureStartupError.unsupportedTapAPI
                } else {
                    $0.startFailure = .capture
                }
            }
            let screen = MockCaptureBackend()
            let offerCount = OSAllocatedUnfairLock(initialState: 0)
            let provider = MockSTTProvider(id: .apple)
            let service = SystemAudioService(
                captureBackend: tap, screenCaptureFallback: screen,
                requestCompatibilityConsent: {
                    offerCount.withLock { $0 += 1 }
                    return false
                },
                provider: provider
            )
            let stream = await service.start(generation: 1)
            let events = try await collectAllEvents(from: stream)
            XCTAssertEqual(events, [
                .status(.checking), .status(.needsPermission(.systemAudio)),
                .status(unsupported ? .stopped : .failed(.capture)),
            ])
            XCTAssertEqual(offerCount.withLock { $0 }, unsupported ? 1 : 0)
            XCTAssertEqual(screen.checkCount, 0)
            XCTAssertEqual(screen.requestCount, 0)
            XCTAssertNil(screen.requestedFormat(for: 1))
            try await stopService(service, generation: 2)
            XCTAssertEqual(provider.session(for: 1)?.cancelCount, 1)
        }
    }

    func testStopDuringConsentRejectsLateAcceptanceBeforeScreenPreflight() async throws {
        let tap = MockCaptureBackend {
            $0.systemPermission = .checkedAtStart
            $0.startError = CaptureStartupError.unsupportedTapAPI
        }
        let screen = MockCaptureBackend()
        let (offered, reportOffer) = AsyncStream<Void>.makeStream()
        let (decision, releaseDecision) = AsyncStream<Void>.makeStream()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(
            captureBackend: tap, screenCaptureFallback: screen,
            requestCompatibilityConsent: {
                reportOffer.yield(())
                await Task.detached {
                    for await _ in decision { break }
                }.value
                return true
            },
            provider: provider
        )
        let events = await service.start(generation: 1)
        let offerReader = BoundedStreamReader(offered)
        _ = try await offerReader.next(description: "compatibility offered")
        let stop = Task { await service.stop(generation: 2) }
        let result = try await collectAllEvents(from: events)
        XCTAssertEqual(result, [.status(.checking), .status(.needsPermission(.systemAudio)), .status(.stopped)])
        releaseDecision.finish()
        await stop.value
        XCTAssertEqual(screen.checkCount, 0)
        XCTAssertNil(screen.requestedFormat(for: 1))
        XCTAssertEqual(provider.session(for: 1)?.cancelCount, 1)
    }

    func testKnownTapDenialSkipsProviderAndFallback() async throws {
        let tap = MockCaptureBackend { $0.systemPermission = .denied }
        let screen = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(
            captureBackend: tap, screenCaptureFallback: screen,
            requestCompatibilityConsent: { true }, provider: provider
        )

        let stream = await service.start(generation: 1)
        let events = try await collectAllEvents(from: stream)
        XCTAssertEqual(events, [
            .status(.checking), .status(.needsPermission(.systemAudio)), .status(.failed(.denied(.systemAudio))),
        ])
        XCTAssertNil(provider.session(for: 1))
        XCTAssertEqual(tap.requestCount, 0)
        XCTAssertNil(tap.requestedFormat(for: 1))
        XCTAssertEqual(screen.checkCount, 0)
    }

    func testLateCaptureSuccessStopsCaptureAndCancelsPreparedProviderOnce() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let tap = MockCaptureBackend { $0.startGate = gate }
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: tap, provider: provider)
        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        _ = try await reader.next(description: "checking")
        let deadline = ContinuousClock.now + .seconds(1)
        while tap.requestedFormat(for: 1) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNotNil(tap.requestedFormat(for: 1))
        let stop = Task { await service.stop(generation: 2) }
        let status = try await reader.next(description: "stop before startup returns")
        XCTAssertEqual(status, .status(.stopped))
        release.finish()
        await stop.value
        XCTAssertEqual(tap.session(for: 1)?.stopCount, 1)
        XCTAssertEqual(provider.session(for: 1)?.cancelCount, 1)
    }

    func testTapSetupPermissionStatusIsTechnicalButRecordingDenialIsTerminal() async throws {
        var hal = CoreAudioTapHAL()
        hal.readProperty = { _, _, _, _, _, _ in kAudioDevicePermissionsError }
        let backend = LiveCoreAudioTapBackend(hal: hal)
        let format = STTPCMFormat(sampleRate: 16_000, channelCount: 1, sampleFormat: .float32, isInterleaved: false)
        do {
            _ = try await backend.startCapture(generation: 1, targetFormat: format)
            XCTFail("PID translation should fail")
        } catch {
            let failure = try XCTUnwrap(error as? NativeCaptureStartFailure)
            XCTAssertEqual(failure.failure, .capture)
            await failure.cleanup.value
        }
        XCTAssertEqual(CoreAudioTapHAL.recordingStartFailure(kAudioDevicePermissionsError), .denied(.systemAudio))
        XCTAssertEqual(CoreAudioTapHAL.recordingStartFailure(kAudioHardwareUnsupportedOperationError), .capture)
        XCTAssertNil(CoreAudioTapHAL.recordingStartFailure(noErr))
        let canRestart = await backend.canStartNewCapture()
        XCTAssertTrue(canRestart)
    }

    func testTapRollbackDestroysOnlyAcquiredHandlesAndBlocksOnUnsafeCleanup() async throws {
        let target = STTPCMFormat(sampleRate: 16_000, channelCount: 1, sampleFormat: .float32, isInterleaved: false)
        for cleanupFails in [false, true] {
            let trace = OSAllocatedUnfairLock(initialState: [String]())
            var hal = CoreAudioTapHAL()
            hal.readProperty = { _, address, _, _, _, data in
                switch address.pointee.mSelector {
                case kAudioHardwarePropertyTranslatePIDToProcessObject:
                    data.assumingMemoryBound(to: AudioObjectID.self).pointee = 10
                    return noErr
                case kAudioTapPropertyUID:
                    data.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee =
                        Unmanaged.passRetained("synthetic-tap" as CFString)
                    return noErr
                default:
                    trace.withLock { $0.append("format") }
                    return kAudioHardwareUnspecifiedError
                }
            }
            hal.createTap = { _, id in
                id.pointee = 20
                trace.withLock { $0.append("create tap") }
                return noErr
            }
            hal.createAggregate = { _, id in
                id.pointee = 30
                trace.withLock { $0.append("create aggregate") }
                return noErr
            }
            hal.destroyAggregate = { id in
                XCTAssertEqual(id, 30)
                trace.withLock { $0.append("destroy aggregate") }
                return cleanupFails ? kAudioHardwareUnspecifiedError : noErr
            }
            hal.destroyTap = { id in
                XCTAssertEqual(id, 20)
                trace.withLock { $0.append("destroy tap") }
                return noErr
            }
            let tap = LiveCoreAudioTapBackend(hal: hal)
            for generation: UInt64 in [1, 2] {
                do {
                    _ = try await tap.startCapture(generation: generation, targetFormat: target)
                    XCTFail("Expected synthetic setup failure")
                } catch let failure as NativeCaptureStartFailure {
                    XCTAssertEqual(failure.failure, .capture)
                    await failure.cleanup.value
                } catch {
                    XCTAssertTrue(cleanupFails && generation == 2)
                    XCTAssertEqual(error as? AudioFailure, .capture)
                }
            }
            let canRestart = await tap.canStartNewCapture()
            XCTAssertEqual(canRestart, !cleanupFails)
            let attempt = ["create tap", "create aggregate", "format", "destroy aggregate"]
            let successfulRollback = attempt + ["destroy tap"]
            XCTAssertEqual(trace.withLock { $0 }, cleanupFails ? attempt : successfulRollback + successfulRollback)
        }
    }

    func testTapRingCopiesBorrowedInputAndLatchesOverflow() throws {
        let ring = try XCTUnwrap(TapInputRing(maximumFrames: 16, planeCount: 1, channelsPerPlane: 1, bytesPerFrame: 4))
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var sample: Float = 0.25
        var time = AudioTimeStamp()
        time.mSampleTime = 123
        ring.arm()
        withUnsafeMutablePointer(to: &sample) { source in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: source)
            )
            for _ in 0...TapInputRing.capacity {
                _ = TapInputIOProc(1, nil, &list, &time, nil, nil, UnsafeMutableRawPointer(ring.context))
            }
            source.pointee = 0
        }
        XCTAssertEqual(ring.failure, .discontinuity)
        let (owned, copiedTime) = try XCTUnwrap(ring.read(format: format))
        XCTAssertEqual(owned.floatChannelData?[0][0], 0.25)
        XCTAssertEqual(copiedTime.mSampleTime, 123)
        XCTAssertEqual(owned.frameLength, 1)
    }

    func testSilenceTriggersPlaybackGuidanceAndClearsOnActivity() async throws {
        let tap = MockCaptureBackend { $0.systemPermission = .checkedAtStart }
        let service = SystemAudioService(captureBackend: tap, provider: MockSTTProvider(id: .apple))
        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        for _ in 0..<4 { _ = try await reader.next(description: "startup") }
        let capture = try XCTUnwrap(tap.session(for: 1))
        let now = ContinuousClock.now
        capture.sendEvent(.activity(range: .zero ..< .seconds(8), isSpeechActive: false, observedAt: now))
        let quiet = try await reader.next(description: "quiet playback")
        XCTAssertEqual(quiet, .playbackQuiet(true))
        capture.sendEvent(.activity(range: .seconds(8) ..< .seconds(9), isSpeechActive: true, observedAt: now))
        let resumed = try await reader.next(description: "playback resumed")
        XCTAssertEqual(resumed, .playbackQuiet(false))
        try await stopService(service, generation: 2)
    }

    func testInputStartupTimeoutReportsCapture() async throws {
        let format = STTPCMFormat(sampleRate: 16_000, channelCount: 1, sampleFormat: .float32, isInterleaved: false)
        let bridge = AudioInputBridge(generation: 1, targetFormat: format)
        defer { bridge.close() }
        do {
            try await bridge.waitForInput(timeout: .zero)
            XCTFail("Expected a timeout without input")
        } catch {
            XCTAssertEqual(error as? AudioFailure, .capture)
        }
    }

    func testSystemAudioPermissionDeniedEmitsNeedsPermissionThenFailedAndFinishes() async throws {
        let capture = MockCaptureBackend {
            $0.systemPermission = .needsPrompt
            $0.systemRequestGranted = false
        }
        let provider = MockSTTProvider(id: .tinyASR)
        let fallback = MockSTTProvider(id: .apple)
        let service = SystemAudioService(
            captureBackend: capture,
            provider: provider,
            fallbackProvider: fallback
        )

        let stream = await service.start(generation: 1)
        let events = try await collectAllEvents(from: stream)

        XCTAssertEqual(
            events,
            [
                .status(.checking),
                .status(.needsPermission(.systemAudio)),
                .status(.failed(.denied(.systemAudio))),
            ]
        )
        XCTAssertEqual(capture.startCallCount, 0)
    }

    func testSystemAudioPermissionGrantedAfterPromptTransitionsToListening() async throws {
        let capture = MockCaptureBackend {
            $0.systemPermission = .needsPrompt
            $0.systemRequestGranted = true
        }
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)

        let s1 = try await reader.next(description: "checking")
        XCTAssertEqual(s1, .status(.checking))
        let s2 = try await reader.next(description: "needsPermission")
        XCTAssertEqual(s2, .status(.needsPermission(.systemAudio)))
        let s3 = try await reader.next(description: "checking after grant")
        XCTAssertEqual(s3, .status(.checking))
        let s4Provider = try await reader.next(description: "active provider")
        XCTAssertEqual(s4Provider, .providerSelected(.apple, fallbackReason: nil))
        let s4 = try await reader.next(description: "listening")
        XCTAssertEqual(s4, .status(.listening))

        try await stopService(service, generation: 2)
        let s5 = try await reader.next(description: "stopped")
        XCTAssertEqual(s5, .status(.stopped))
        let s6 = try await reader.next(description: "stream end")
        XCTAssertNil(s6)
    }

    func testSpeechPermissionDeniedFailsCleanly() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple) {
            $0.readiness = .permissionDenied(.speech)
        }
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let events = try await collectAllEvents(from: stream)
        XCTAssertEqual(
            events,
            [
                .status(.checking),
                .status(.needsPermission(.speech)),
                .status(.failed(.denied(.speech))),
            ]
        )
    }

    func testAssetDownloadProgressIncludingUnknownFractionThenListening() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple) {
            $0.readiness = .assetsMissing
            $0.installFractions = [nil, 0.25, 0.25, 1.0]
        }
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)

        let a1 = try await reader.next(description: "checking")
        XCTAssertEqual(a1, .status(.checking))
        let a2 = try await reader.next(description: "needsAssets")
        XCTAssertEqual(a2, .status(.needsAssets))
        let a3 = try await reader.next(description: "downloading nil")
        XCTAssertEqual(a3, .status(.downloading(fraction: nil)))
        let a4 = try await reader.next(description: "downloading 0.25")
        XCTAssertEqual(a4, .status(.downloading(fraction: 0.25)))
        let a5 = try await reader.next(description: "downloading 1.0")
        XCTAssertEqual(a5, .status(.downloading(fraction: 1.0)))
        let a6Provider = try await reader.next(description: "active provider")
        XCTAssertEqual(a6Provider, .providerSelected(.apple, fallbackReason: nil))
        let a6 = try await reader.next(description: "listening")
        XCTAssertEqual(a6, .status(.listening))
        XCTAssertEqual(provider.installCount, 1)

        try await stopService(service, generation: 2)
        let a7 = try await reader.next(description: "stopped")
        XCTAssertEqual(a7, .status(.stopped))
        let a8 = try await reader.next(description: "stream end")
        XCTAssertNil(a8)
    }

    func testMissingAssetFailureAndUnsupportedLocaleStates() async throws {
        let missingCapture = MockCaptureBackend()
        let missingProvider = MockSTTProvider(id: .apple) {
            $0.readiness = .assetsMissing
            $0.installError = STTProviderError.assetsMissing
        }
        let assetService = SystemAudioService(captureBackend: missingCapture, provider: missingProvider)
        let assetStream = await assetService.start(generation: 1)
        let assetEvents = try await collectAllEvents(from: assetStream)
        XCTAssertEqual(
            assetEvents,
            [
                .status(.checking),
                .status(.needsAssets),
                .status(.failed(.assets)),
            ]
        )

        let unsupportedCapture = MockCaptureBackend()
        let unsupportedProvider = MockSTTProvider(id: .apple) {
            $0.readiness = .unsupportedLocale
        }
        let unsupportedService = SystemAudioService(captureBackend: unsupportedCapture, provider: unsupportedProvider)
        let unsupportedStream = await unsupportedService.start(generation: 1)
        let unsupportedEvents = try await collectAllEvents(from: unsupportedStream)
        XCTAssertEqual(
            unsupportedEvents,
            [
                .status(.checking),
                .status(.failed(.unsupportedLocale)),
            ]
        )
    }

    func testTinyASRUnreadyFallsBackToReadyAppleWithoutPromptOrDownload() async throws {
        let capture = MockCaptureBackend()
        let tinyASR = MockSTTProvider(id: .tinyASR) {
            $0.readiness = .assetsMissing
        }
        let apple = MockSTTProvider(id: .apple) {
            $0.readiness = .ready
            $0.requiredPCMFormat = STTPCMFormat(
                sampleRate: 24_000,
                channelCount: 1,
                sampleFormat: .int16,
                isInterleaved: false
            )
        }
        let service = SystemAudioService(
            captureBackend: capture,
            providerSelector: { apple },
            fallbackProvider: apple,
            experimentalProvider: tinyASR
        )

        let stream = await service.start(generation: 1, provider: .tinyASR)
        let reader = BoundedStreamReader(stream)
        let s1 = try await reader.next(description: "checking")
        XCTAssertEqual(s1, .status(.checking))
        let s2Provider = try await reader.next(description: "active provider")
        XCTAssertEqual(s2Provider, .providerSelected(.apple, fallbackReason: "tinyASR Japanese model is not installed."))
        let s2 = try await reader.next(description: "listening")
        XCTAssertEqual(s2, .status(.listening))

        let activeProvider = await service.activeProviderID
        let fallbackInfo = await service.activeFallbackInfo
        XCTAssertEqual(activeProvider, .apple)
        XCTAssertEqual(fallbackInfo?.requestedProvider, .tinyASR)
        XCTAssertEqual(fallbackInfo?.activeProvider, .apple)
        XCTAssertEqual(apple.installCount, 0)
        XCTAssertEqual(apple.permissionRequestCount, 0)
        XCTAssertEqual(tinyASR.installCount, 0)
        XCTAssertEqual(capture.requestedFormat(for: 1)?.sampleRate, 24_000)

        try await stopService(service, generation: 2)
    }

    func testTinyASRUnreadyDoesNotFallbackWhenAppleNotReady() async throws {
        let capture = MockCaptureBackend()
        let tinyASR = MockSTTProvider(id: .tinyASR) {
            $0.readiness = .assetsMissing
        }
        let apple = MockSTTProvider(id: .apple) {
            $0.readiness = .assetsMissing
        }
        let service = SystemAudioService(
            captureBackend: capture,
            provider: tinyASR,
            fallbackProvider: apple
        )

        let stream = await service.start(generation: 1)
        let events = try await collectAllEvents(from: stream)
        XCTAssertEqual(events, [
            .status(.checking),
            .providerUnavailable(reason: "Download the tinyASR Japanese model in Transcription settings."),
            .status(.failed(.assets)),
        ])
        XCTAssertEqual(apple.installCount, 0)
        XCTAssertEqual(tinyASR.installCount, 0)
    }

    func testTinyASRStartUses16kMonoFloat32AndNeverRequestsSpeechPermission() async throws {
        let capture = MockCaptureBackend()
        let tinyASR = MockSTTProvider(id: .tinyASR) {
            $0.readiness = .ready
            $0.requiredPCMFormat = .tinyASR16kMonoFloat32
        }
        let service = SystemAudioService(captureBackend: capture, provider: tinyASR)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        _ = try await reader.next(description: "checking")
        let listeningProvider = try await reader.next(description: "active provider")
        XCTAssertEqual(listeningProvider, .providerSelected(.tinyASR, fallbackReason: nil))
        let listening = try await reader.next(description: "listening")
        XCTAssertEqual(listening, .status(.listening))

        XCTAssertEqual(capture.requestedFormat(for: 1), .tinyASR16kMonoFloat32)
        XCTAssertEqual(tinyASR.permissionRequestCount, 0)
        let activeProvider = await service.activeProviderID
        XCTAssertEqual(activeProvider, .tinyASR)

        try await stopService(service, generation: 2)
    }

    func testStalledAudioEventConsumerReceivesTerminalDiscontinuity() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider()
        let service = SystemAudioService(captureBackend: capture, provider: provider)
        let stream = await service.start(generation: 1)
        try await withTimeout(description: "overflow coordinator queue while consumer is stalled") {
            while capture.session(for: 1) == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            let captureSession = try XCTUnwrap(capture.session(for: 1))
            let session = try XCTUnwrap(provider.session(for: 1))
            for index in 0..<80 {
                session.send(STTTranscriptEvent(
                    generation: 1,
                    segmentID: UInt64(index + 1),
                    range: .seconds(index * 3) ..< .seconds(index * 3 + 1),
                    text: "文章\(index)です。",
                    isFinal: true
                ))
            }
            while captureSession.stopCount == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        let events = try await collectAllEvents(from: stream, description: "terminal discontinuity")
        XCTAssertEqual(events.last, .status(.failed(.discontinuity)))
        XCTAssertFalse(events.contains { event in
            if case .final = event { return true }
            return false
        })
        try await stopService(service, generation: 2)
    }

    func testPCMOnlyCompletionIsTerminal() async throws {
        let capture = MockCaptureBackend()
        let service = SystemAudioService(captureBackend: capture, provider: MockSTTProvider(id: .apple))
        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        _ = try await reader.next(description: "checking")
        _ = try await reader.next(description: "provider")
        _ = try await reader.next(description: "listening")
        let session = try XCTUnwrap(capture.session(for: 1))
        session.finishPCM()
        let failure = try await reader.next(description: "PCM completion failure")
        XCTAssertEqual(failure, .status(.failed(.capture)))
        try await stopService(service, generation: 2)
        XCTAssertEqual(session.stopCount, 1)
    }

    func testUnexpectedStreamEndReportsCaptureFailureAndAllowsFreshRetry() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream1 = await service.start(generation: 1)
        let reader1 = BoundedStreamReader(stream1)
        let e1 = try await reader1.next(description: "gen1 checking")
        XCTAssertEqual(e1, .status(.checking))
        let e2Provider = try await reader1.next(description: "active provider")
        XCTAssertEqual(e2Provider, .providerSelected(.apple, fallbackReason: nil))
        let e2 = try await reader1.next(description: "gen1 listening")
        XCTAssertEqual(e2, .status(.listening))

        let session1 = try XCTUnwrap(capture.session(for: 1))
        let release = session1.stallStop()
        defer { release.finish() }
        session1.finishStreams()

        let e3 = try await reader1.next(description: "gen1 failed(.capture)")
        XCTAssertEqual(e3, .status(.failed(.capture)))
        let e4 = try await reader1.next(description: "gen1 end")
        XCTAssertNil(e4)

        // Retry with a fresh monotonically increasing generation succeeds.
        let stream2 = await service.start(generation: 2)
        let reader2 = BoundedStreamReader(stream2)
        let r1 = try await reader2.next(description: "gen2 checking")
        XCTAssertEqual(r1, .status(.checking))
        XCTAssertNil(capture.session(for: 2))
        release.finish()
        let r2Provider = try await reader2.next(description: "active provider")
        XCTAssertEqual(r2Provider, .providerSelected(.apple, fallbackReason: nil))
        let r2 = try await reader2.next(description: "gen2 listening")
        XCTAssertEqual(r2, .status(.listening))

        try await stopService(service, generation: 3)
        let r3 = try await reader2.next(description: "gen2 stopped")
        XCTAssertEqual(r3, .status(.stopped))
        let r4 = try await reader2.next(description: "gen2 end")
        XCTAssertNil(r4)
    }

    func testMidSessionSTTProviderErrorTearsDownCaptureAndAllowsRetry() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .tinyASR)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        _ = try await reader.next(description: "checking")
        let listeningProvider = try await reader.next(description: "active provider")
        XCTAssertEqual(listeningProvider, .providerSelected(.tinyASR, fallbackReason: nil))
        let listening = try await reader.next(description: "listening")
        XCTAssertEqual(listening, .status(.listening))

        let captureSession = try XCTUnwrap(capture.session(for: 1))
        let sttSession = try XCTUnwrap(provider.session(for: 1))
        sttSession.failEvents(with: STTProviderError.runtimeFailure(reason: "decoder crash"))

        let failed = try await reader.next(description: "failed(.analysis)")
        XCTAssertEqual(failed, .status(.failed(.analysis)))
        let ended = try await reader.next(description: "stream end")
        XCTAssertNil(ended)
        try await stopService(service, generation: 2)
        XCTAssertGreaterThanOrEqual(captureSession.stopCount, 1)
        XCTAssertGreaterThanOrEqual(sttSession.cancelCount, 1)
    }

    func testMidSessionPCMPumpAppendErrorFailsAndTearsDown() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .tinyASR)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        _ = try await reader.next(description: "checking")
        let listeningProvider = try await reader.next(description: "active provider")
        XCTAssertEqual(listeningProvider, .providerSelected(.tinyASR, fallbackReason: nil))
        let listening = try await reader.next(description: "listening")
        XCTAssertEqual(listening, .status(.listening))

        let captureSession = try XCTUnwrap(capture.session(for: 1))
        let sttSession = try XCTUnwrap(provider.session(for: 1))
        sttSession.setAppendError(STTProviderError.runtimeFailure(reason: "pcm overflow"))

        let chunk = STTPCMChunk.float32Mono(
            generation: 1,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )
        captureSession.sendChunk(chunk)

        let failed = try await reader.next(description: "failed(.analysis) from pcmPump")
        XCTAssertEqual(failed, .status(.failed(.analysis)))
        let ended = try await reader.next(description: "stream end after pcmPump failure")
        XCTAssertNil(ended)
        try await stopService(service, generation: 2)
        XCTAssertGreaterThanOrEqual(captureSession.stopCount, 1)
        XCTAssertGreaterThanOrEqual(sttSession.cancelCount, 1)
    }

    func testDiscontinuitySignalFailsSessionAndTearsDownCapture() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        let d1 = try await reader.next(description: "checking")
        XCTAssertEqual(d1, .status(.checking))
        let d2Provider = try await reader.next(description: "active provider")
        XCTAssertEqual(d2Provider, .providerSelected(.apple, fallbackReason: nil))
        let d2 = try await reader.next(description: "listening")
        XCTAssertEqual(d2, .status(.listening))

        let session = try XCTUnwrap(capture.session(for: 1))
        session.sendEvent(.failure(.discontinuity))

        let d3 = try await reader.next(description: "failed(.discontinuity)")
        XCTAssertEqual(d3, .status(.failed(.discontinuity)))
        let d4 = try await reader.next(description: "stream end")
        XCTAssertNil(d4)
        try await stopService(service, generation: 2)
        XCTAssertEqual(session.stopCount, 1)
    }

    func testGenerationFencingRejectsStaleStartAndStaleStopAndDropsLateCallbacks() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream1 = await service.start(generation: 5)
        let reader1 = BoundedStreamReader(stream1)
        let g1 = try await reader1.next(description: "gen5 checking")
        XCTAssertEqual(g1, .status(.checking))
        let g2Provider = try await reader1.next(description: "active provider")
        XCTAssertEqual(g2Provider, .providerSelected(.apple, fallbackReason: nil))
        let g2 = try await reader1.next(description: "gen5 listening")
        XCTAssertEqual(g2, .status(.listening))
        let stt1 = try XCTUnwrap(provider.session(for: 5))

        // Stale start (<= 5) returns an immediately finished stream without disturbing generation 5.
        let staleStream = await service.start(generation: 4)
        let staleEvents = try await collectAllEvents(from: staleStream)
        XCTAssertTrue(staleEvents.isEmpty)
        let equalStream = await service.start(generation: 5)
        let equalEvents = try await collectAllEvents(from: equalStream)
        XCTAssertTrue(equalEvents.isEmpty)

        // Stale stop (<= 5) is ignored.
        try await stopService(service, generation: 5)

        // Generation 5 is still alive and delivering events.
        let seg = TranscriptSegment(text: "確認テストですか？", range: Duration.zero..<Duration.seconds(1))
        stt1.send(STTTranscriptEvent(generation: 5, segmentID: 1, range: seg.range, text: seg.text, isFinal: false))
        let g3 = try await reader1.next(description: "gen5 volatile")
        XCTAssertEqual(g3, .volatile(seg))

        // Newer generation 6 supersedes generation 5 and closes stream1.
        let stream2 = await service.start(generation: 6)
        let g4 = try await reader1.next(description: "gen5 stopped")
        XCTAssertEqual(g4, .status(.stopped))
        let g5 = try await reader1.next(description: "gen5 end")
        XCTAssertNil(g5)

        let reader2 = BoundedStreamReader(stream2)
        let g6 = try await reader2.next(description: "gen6 checking")
        XCTAssertEqual(g6, .status(.checking))
        let g7Provider = try await reader2.next(description: "active provider")
        XCTAssertEqual(g7Provider, .providerSelected(.apple, fallbackReason: nil))
        let g7 = try await reader2.next(description: "gen6 listening")
        XCTAssertEqual(g7, .status(.listening))

        // Late callback sent to old session cannot leak into generation 6.
        stt1.send(
            STTTranscriptEvent(
                generation: 5,
                segmentID: 2,
                range: Duration.seconds(2)..<Duration.seconds(3),
                text: "古いコールバック",
                isFinal: false
            )
        )

        try await stopService(service, generation: 7)
        let g8 = try await reader2.next(description: "gen6 stopped")
        XCTAssertEqual(g8, .status(.stopped))
        let g9 = try await reader2.next(description: "gen6 end")
        XCTAssertNil(g9)
    }

    func testStopWhenAlreadyStoppedIsSafe() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)
        try await stopService(service, generation: 1)
        try await stopService(service, generation: 2)
        XCTAssertEqual(capture.startCallCount, 0)
    }

    func testMidSessionPermissionRevocationFailsAndTearsDown() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        let p1 = try await reader.next(description: "checking")
        XCTAssertEqual(p1, .status(.checking))
        let p2Provider = try await reader.next(description: "active provider")
        XCTAssertEqual(p2Provider, .providerSelected(.apple, fallbackReason: nil))
        let p2 = try await reader.next(description: "listening")
        XCTAssertEqual(p2, .status(.listening))

        let session = try XCTUnwrap(capture.session(for: 1))
        session.sendEvent(.failure(.denied(.systemAudio)))

        let guidance = try await reader.next(description: "revocation guidance")
        XCTAssertEqual(guidance, .status(.needsPermission(.systemAudio)))
        let p3 = try await reader.next(description: "failed(.denied)")
        XCTAssertEqual(p3, .status(.failed(.denied(.systemAudio))))
        let p4 = try await reader.next(description: "stream end")
        XCTAssertNil(p4)
        try await stopService(service, generation: 2)
        XCTAssertGreaterThanOrEqual(session.stopCount, 1)
    }

    func testConsumerCancellationTearsDownCaptureAndSTTSession() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream = await service.start(generation: 1)
        let ready = expectation(description: "entered listening")
        let consumerTask = Task {
            for await event in stream {
                if event == .status(.listening) {
                    ready.fulfill()
                }
            }
        }

        await fulfillment(of: [ready], timeout: 2.0)
        let captureSession = try XCTUnwrap(capture.session(for: 1))
        let sttSession = try XCTUnwrap(provider.session(for: 1))

        consumerTask.cancel()
        try await withTimeout(description: "consumer task cancellation") {
            await consumerTask.value
        }

        for _ in 0..<50 where captureSession.stopCount == 0 || sttSession.cancelCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(captureSession.stopCount, 1)
        XCTAssertGreaterThanOrEqual(sttSession.cancelCount, 1)
    }

    // MARK: - AudioInputBridge Conversion, Activity & Discontinuity Tests

    func testAudioInputBridgeConverts48kStereoTo16kMonoOwnedChunksAndDetectsSpeechActivity() async throws {
        let sourceFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )

        let bridge = AudioInputBridge(
            generation: 1,
            targetFormat: .tinyASR16kMonoFloat32,
            configuration: AudioInputBridgeConfiguration(maxBufferedInputs: 16, speechRMSThreshold: 0.01)
        )

        let origin = ContinuousClock().now
        let activeBuffer = try makePCMBuffer(format: sourceFormat, frameCount: 4800, amplitude: 0.2)
        let silentBuffer = try makePCMBuffer(format: sourceFormat, frameCount: 4800, amplitude: 0.0)

        bridge.processPCMBuffer(
            activeBuffer,
            presentationTime: CMTime(value: 0, timescale: 48_000),
            duration: CMTime(value: 4800, timescale: 48_000),
            observedAt: origin
        )
        bridge.processPCMBuffer(
            silentBuffer,
            presentationTime: CMTime(value: 4800, timescale: 48_000),
            duration: CMTime(value: 4800, timescale: 48_000),
            observedAt: origin.advanced(by: .milliseconds(100))
        )
        bridge.close()
        bridge.close()

        let chunks = try await collectAllEvents(from: bridge.pcmChunks, description: "bridge pcmChunks")
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].generation, 1)
        XCTAssertEqual(chunks[0].format, .tinyASR16kMonoFloat32)
        XCTAssertTrue(chunks[0].hasValidByteCount)
        XCTAssertNotNil(chunks[0].monoFloat32Samples())

        // Verify AVAudioPCMBuffer round-trip used by AppleSTTSession.
        let targetAVFormat = try XCTUnwrap(AVAudioFormat(sttPCMFormat: .tinyASR16kMonoFloat32))
        let reconstructed = try XCTUnwrap(chunks[0].makeAVAudioPCMBuffer(format: targetAVFormat))
        XCTAssertEqual(Int(reconstructed.frameLength), chunks[0].frameCount)

        let bridgeEvents = try await collectAllEvents(from: bridge.events, description: "bridge events")
        XCTAssertEqual(bridgeEvents.count, 2)

        if case .activity(let r1, let active1, _) = bridgeEvents[0],
           case .activity(let r2, let active2, _) = bridgeEvents[1]
        {
            XCTAssertTrue(active1)
            XCTAssertFalse(active2)
            XCTAssertEqual(r1.lowerBound, .zero)
            XCTAssertGreaterThan(r1.upperBound, .zero)
            XCTAssertEqual(r2.lowerBound, r1.upperBound)
            XCTAssertGreaterThan(r2.upperBound, r2.lowerBound)
        } else {
            XCTFail("Expected two activity events, got: \(bridgeEvents)")
        }
    }

    func testAudioInputBridgeReportsDiscontinuityOnMissingAudioAndBackwardPTS() async throws {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let buffer = try makePCMBuffer(format: format, frameCount: 1600, amplitude: 0.05)

        let gapBridge = AudioInputBridge(
            generation: 1,
            targetFormat: format
        )
        gapBridge.processPCMBuffer(
            buffer,
            presentationTime: CMTime(value: 0, timescale: 16_000),
            duration: CMTime(value: 1600, timescale: 16_000)
        )
        gapBridge.processPCMBuffer(
            buffer,
            presentationTime: CMTime(value: 12_800, timescale: 16_000),
            duration: CMTime(value: 1600, timescale: 16_000)
        )

        let gapEvents = try await collectAllEvents(from: gapBridge.events, description: "gapBridge events")
        XCTAssertEqual(gapEvents.last, .failure(.discontinuity))

        let backwardBridge = AudioInputBridge(
            generation: 2,
            targetFormat: format,
            configuration: AudioInputBridgeConfiguration(maxBackwardToleranceSeconds: 0.02)
        )
        backwardBridge.processPCMBuffer(
            buffer,
            presentationTime: CMTime(value: 16_000, timescale: 16_000),
            duration: CMTime(value: 1600, timescale: 16_000)
        )
        backwardBridge.processPCMBuffer(
            buffer,
            presentationTime: CMTime(value: 8_000, timescale: 16_000),
            duration: CMTime(value: 1600, timescale: 16_000)
        )

        let backwardEvents = try await collectAllEvents(from: backwardBridge.events, description: "backwardBridge events")
        XCTAssertEqual(backwardEvents.last, .failure(.discontinuity))
    }

    func testAudioInputBridgeReportsDiscontinuityOnBoundedQueueOverflow() async throws {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let buffer = try makePCMBuffer(format: format, frameCount: 1600, amplitude: 0.05)

        let bridge = AudioInputBridge(
            generation: 1,
            targetFormat: format,
            configuration: AudioInputBridgeConfiguration(maxBufferedInputs: 2)
        )

        for index in 0..<3 {
            let pts = CMTime(value: CMTimeValue(index * 1600), timescale: 16_000)
            bridge.processPCMBuffer(
                buffer,
                presentationTime: pts,
                duration: CMTime(value: 1600, timescale: 16_000)
            )
        }

        let events = try await collectAllEvents(from: bridge.events, description: "overflow bridge events")
        XCTAssertEqual(events.last, .failure(.discontinuity))
    }

    func testActionableGuidanceMetadata() {
        XCTAssertEqual(AudioPermission.systemAudio.settingsURL?.query, "Privacy_AudioCapture")
        XCTAssertEqual(AudioPermission.screenCaptureFallback.settingsURL?.query, "Privacy_ScreenCapture")
        XCTAssertNotNil(AudioPermission.speech.settingsURL)
        XCTAssertTrue(AudioPermission.systemAudio.prePromptExplanation.contains("never uses your microphone"))
        XCTAssertNotNil(AudioStatus.failed(.denied(.systemAudio)).recoveryGuidance)
        for permission: AudioPermission in [.systemAudio, .screenCaptureFallback, .speech] {
            let status = DisplayProjection.formatAudioStatus(.failed(.denied(permission)))
            XCTAssertEqual(OverlayView.permissionSettingsURL(for: status), permission.settingsURL)
            XCTAssertEqual(OverlayView.audioRecoveryGuidance(for: status), permission.denialRecoveryGuidance)
        }
        XCTAssertNotNil(AudioStatus.failed(.assets).recoveryGuidance)
        XCTAssertNotNil(AudioStatus.failed(.capture).recoveryGuidance)
        XCTAssertEqual(AudioStatus.downloading(fraction: 0.5).userFacingSummary, "Downloading Japanese speech model (50%)")
        XCTAssertEqual(AudioStatus.downloading(fraction: nil).userFacingSummary, "Downloading Japanese speech model…")
    }

    // MARK: - M6 & M7 Regression Tests

    func testM6DelayedSilentActivityStampsDetectionFromServiceClockNotOldObservation() async throws {
        let origin = ContinuousClock().now
        let clock = FixedAudioClock(now: origin)
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider, clock: clock)

        let stream = await service.start(generation: 1)
        let reader = BoundedStreamReader(stream)
        _ = try await reader.next(description: "checking")
        _ = try await reader.next(description: "active provider")
        _ = try await reader.next(description: "listening")

        let captureSession = try XCTUnwrap(capture.session(for: 1))
        let sttSession = try XCTUnwrap(provider.session(for: 1))
        let segment = TranscriptSegment(text: "強みは何ですか？", range: Duration.zero..<Duration.seconds(2))

        let speechObservedAt = origin.advanced(by: .seconds(2))
        clock.advance(by: .seconds(2))
        captureSession.sendEvent(.activity(range: Duration.zero..<Duration.seconds(2), isSpeechActive: true, observedAt: speechObservedAt))

        clock.advance(by: .milliseconds(100))
        sttSession.send(STTTranscriptEvent(generation: 1, segmentID: 1, range: segment.range, text: segment.text, isFinal: true))
        let finalEvent = try await reader.next(description: "final segment")
        XCTAssertEqual(finalEvent, .final(segment))

        let silentObservedAt = origin.advanced(by: .milliseconds(2500))
        clock.advance(by: .milliseconds(1200))
        let expectedDetectedAt = origin.advanced(by: .milliseconds(3300))
        captureSession.sendEvent(.activity(range: Duration.seconds(2)..<Duration.milliseconds(2500), isSpeechActive: false, observedAt: silentObservedAt))

        let questionEvent = try await reader.next(description: "questionEnd")
        XCTAssertEqual(
            questionEvent,
            .questionEnd(
                DetectedQuestion(
                    segment: segment,
                    speechEnd: speechObservedAt,
                    detectedEnd: expectedDetectedAt
                )
            )
        )

        try await stopService(service, generation: 2)
    }

    func testM7StopRelayAndRetiredSessionsDeallocateAfterRepeatedStartsFailedStartsAndRevocation() async throws {
        final class DummyCaptureHolder: @unchecked Sendable {
            let proxy: ScreenCaptureAudioOutputProxy
            let relay: CaptureSessionStopRelay<DummyCaptureHolder>
            var failures: [AudioFailure] = []

            init(format: AVAudioFormat) {
                let bridge = AudioInputBridge(generation: 1, targetFormat: format)
                let relay = CaptureSessionStopRelay<DummyCaptureHolder>()
                self.relay = relay
                self.proxy = ScreenCaptureAudioOutputProxy(
                    generation: 1,
                    bridge: bridge,
                    onStreamStopped: { _, failure in
                        relay.currentTarget()?.failures.append(failure)
                    }
                )
                relay.attach(self)
            }
        }

        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        weak var weakHolder: DummyCaptureHolder?
        do {
            let holder = DummyCaptureHolder(format: format)
            weakHolder = holder
            XCTAssertNotNil(holder.relay.currentTarget())
            holder.relay.detach()
            XCTAssertNil(holder.relay.currentTarget())
        }
        XCTAssertNil(weakHolder, "CaptureSessionStopRelay must not create a strong retain cycle")

        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple)
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream1 = await service.start(generation: 1)
        let reader1 = BoundedStreamReader(stream1)
        _ = try await reader1.next(description: "gen1 checking")
        _ = try await reader1.next(description: "active provider")
        _ = try await reader1.next(description: "gen1 listening")
        weak var weakCapture1 = capture.session(for: 1)
        weak var weakSTT1 = provider.session(for: 1)
        XCTAssertNotNil(weakCapture1)
        XCTAssertNotNil(weakSTT1)

        let stream2 = await service.start(generation: 2)
        let reader2 = BoundedStreamReader(stream2)
        _ = try await reader2.next(description: "gen2 checking")
        _ = try await reader2.next(description: "active provider")
        _ = try await reader2.next(description: "gen2 listening")
        weak var weakCapture2 = capture.session(for: 2)

        capture.session(for: 2)?.sendEvent(.failure(.denied(.systemAudio)))
        let guidance = try await reader2.next(description: "gen2 revocation guidance")
        XCTAssertEqual(guidance, .status(.needsPermission(.systemAudio)))
        let revokedEvent = try await reader2.next(description: "gen2 revoked")
        XCTAssertEqual(revokedEvent, .status(.failed(.denied(.systemAudio))))
        let revokedEnd = try await reader2.next(description: "gen2 revoked end")
        XCTAssertNil(revokedEnd)

        capture.update { $0.startFailure = .capture }
        let stream3 = await service.start(generation: 3)
        let failedEvents = try await collectAllEvents(from: stream3)
        XCTAssertEqual(failedEvents.last, .status(.failed(.capture)))

        capture.releaseStoredObjects()
        provider.releaseStoredObjects()
        try await stopService(service, generation: 4)
        await Task.yield()

        XCTAssertNil(weakCapture1, "Superseded capture session must deallocate")
        XCTAssertNil(weakSTT1, "Superseded STT session must deallocate")
        XCTAssertNil(weakCapture2, "Revoked capture session must deallocate")
    }

    func testM7UnexpectedCancellationDuringPrepareAndStartEmitsActionableFailureAndCancelsSessionOnce() async throws {
        let capture = MockCaptureBackend()
        let provider = MockSTTProvider(id: .apple) {
            $0.createError = CancellationError()
        }
        let service = SystemAudioService(captureBackend: capture, provider: provider)

        let stream1 = await service.start(generation: 1)
        let events1 = try await collectAllEvents(from: stream1)
        XCTAssertEqual(events1, [.status(.checking), .status(.failed(.assets))])

        provider.update { $0.createError = nil }
        capture.update { $0.startError = CancellationError() }
        let stream2 = await service.start(generation: 2)
        let events2 = try await collectAllEvents(from: stream2)
        XCTAssertEqual(events2, [.status(.checking), .status(.failed(.capture))])
        XCTAssertEqual(provider.session(for: 2)?.cancelCount, 1)

        capture.update {
            $0.startError = nil
            $0.startFailure = .capture
        }
        let stream3 = await service.start(generation: 3)
        let events3 = try await collectAllEvents(from: stream3)
        XCTAssertEqual(events3, [.status(.checking), .status(.failed(.capture))])
        XCTAssertEqual(provider.session(for: 3)?.cancelCount, 1)

        capture.update { $0.startFailure = nil }
        let stream4 = await service.start(generation: 4)
        let reader4 = BoundedStreamReader(stream4)
        let r1 = try await reader4.next(description: "gen4 checking")
        XCTAssertEqual(r1, .status(.checking))
        let r2Provider = try await reader4.next(description: "active provider")
        XCTAssertEqual(r2Provider, .providerSelected(.apple, fallbackReason: nil))
        let r2 = try await reader4.next(description: "gen4 listening")
        XCTAssertEqual(r2, .status(.listening))

        try await stopService(service, generation: 5)
        let r3 = try await reader4.next(description: "gen4 stopped")
        XCTAssertEqual(r3, .status(.stopped))
    }

    func testM7SingleTeardownOwnerCancelsAnalyzerStrictlyOnce() async throws {
        let counter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let owner = AnalyzerTeardownOwner {
            counter.withLock { $0 += 1 }
        }

        try await withTimeout(description: "AnalyzerTeardownOwner concurrent cancel") {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        await owner.cancelIfNeeded()
                    }
                }
            }
        }
        XCTAssertEqual(counter.withLock { $0 }, 1)
    }
}
