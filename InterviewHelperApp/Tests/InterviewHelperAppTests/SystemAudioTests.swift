import AVFoundation
import CoreMedia
import Foundation
import NoteCore
import os
import Speech
import XCTest
@testable import InterviewHelperApp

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

    private final class FakePreparedContext: PreparedTranscriptionContext, @unchecked Sendable {
        private let cancelCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)

        var cancelCount: Int {
            cancelCountLock.withLock { $0 }
        }

        func cancel() async {
            cancelCountLock.withLock { $0 += 1 }
        }
    }

    private final class FakeCaptureSession: AudioCaptureSession, @unchecked Sendable {
        let signals: AsyncStream<LiveTranscriptSignal>
        private let continuation: AsyncStream<LiveTranscriptSignal>.Continuation
        private let stopCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)

        init() {
            let (stream, cont) = AsyncStream.makeStream(
                of: LiveTranscriptSignal.self,
                bufferingPolicy: .unbounded
            )
            self.signals = stream
            self.continuation = cont
        }

        var stopCount: Int {
            stopCountLock.withLock { $0 }
        }

        func send(_ signal: LiveTranscriptSignal) {
            continuation.yield(signal)
        }

        func finishSignals() {
            continuation.finish()
        }

        func stop() async {
            stopCountLock.withLock { $0 += 1 }
            continuation.finish()
        }
    }

    private final class MockAudioBackend: AudioPipelineBackend, @unchecked Sendable {
        struct State {
            var systemPermission: AudioPermissionCheckResult = .granted
            var systemRequestGranted: Bool = true
            var speechPermission: AudioPermissionCheckResult = .granted
            var speechRequestGranted: Bool = true
            var assetStatuses: [AudioStatus] = []
            var prepareFailure: AudioFailure?
            var prepareError: (any Error)?
            var startFailure: AudioFailure?
            var startError: (any Error)?
            var sessionsByGeneration: [UInt64: FakeCaptureSession] = [:]
            var preparedByGeneration: [UInt64: FakePreparedContext] = [:]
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

        func prepared(for generation: UInt64) -> FakePreparedContext? {
            lock.withLock { $0.preparedByGeneration[generation] }
        }

        var startCallCount: Int {
            lock.withLock { $0.startCallCount }
        }

        func checkSystemAudioPermission() async -> AudioPermissionCheckResult {
            lock.withLock { $0.systemPermission }
        }

        func requestSystemAudioPermission() async -> Bool {
            lock.withLock { $0.systemRequestGranted }
        }

        func checkSpeechPermission() async -> AudioPermissionCheckResult {
            lock.withLock { $0.speechPermission }
        }

        func requestSpeechPermission() async -> Bool {
            lock.withLock { $0.speechRequestGranted }
        }

        func prepareTranscriptionAndAssets(
            generation: UInt64,
            onStatus: @escaping @Sendable (AudioStatus) -> Void
        ) async throws -> any PreparedTranscriptionContext {
            let (statuses, failure, customError, retain) = lock.withLock {
                ($0.assetStatuses, $0.prepareFailure, $0.prepareError, $0.retainCreatedObjects)
            }
            for status in statuses {
                onStatus(status)
            }
            if let customError {
                throw customError
            }
            if let failure {
                throw failure
            }
            let context = FakePreparedContext()
            if retain {
                lock.withLock { $0.preparedByGeneration[generation] = context }
            }
            return context
        }

        func startCaptureSession(
            generation: UInt64,
            prepared: any PreparedTranscriptionContext
        ) async throws -> any AudioCaptureSession {
            let (failure, customError, retain) = lock.withLock {
                ($0.startFailure, $0.startError, $0.retainCreatedObjects)
            }
            if let customError {
                throw customError
            }
            if let failure {
                throw failure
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
                $0.preparedByGeneration.removeAll()
            }
        }
    }

    // MARK: - Helpers

    private func collectAllEvents(from stream: AsyncStream<AudioEvent>) async -> [AudioEvent] {
        var events: [AudioEvent] = []
        for await event in stream {
            events.append(event)
        }
        return events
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
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend, clock: clock)

        let stream = await service.start(generation: 1)
        var iterator = stream.makeAsyncIterator()

        let first = await iterator.next()
        XCTAssertEqual(first, .status(.checking))

        let second = await iterator.next()
        XCTAssertEqual(second, .status(.listening))

        let session = try XCTUnwrap(backend.session(for: 1))

        // Identical volatile previews are coalesced.
        let v1 = TranscriptSegment(text: "月面図書館では", range: Duration.zero..<Duration.seconds(1))
        session.send(.volatile(v1))
        session.send(.volatile(v1))
        let v2 = TranscriptSegment(text: "月面図書館ではどんな工夫を", range: Duration.zero..<Duration.milliseconds(1500))
        session.send(.volatile(v2))

        let ev1 = await iterator.next()
        XCTAssertEqual(ev1, .volatile(v1))
        let ev2 = await iterator.next()
        XCTAssertEqual(ev2, .volatile(v2))

        // Active audio followed by finalized question + 500ms silent audio emits .final then .questionEnd.
        let finalSeg = TranscriptSegment(
            text: "月面図書館ではどんな工夫をしましたか？",
            range: Duration.zero..<Duration.seconds(2)
        )
        let speechEndInstant = origin.advanced(by: .seconds(2))
        let detectedInstant = origin.advanced(by: .milliseconds(2500))

        session.send(.activity(range: Duration.zero..<Duration.seconds(2), isSpeechActive: true, observedAt: speechEndInstant))
        clock.advance(by: .milliseconds(2100))
        session.send(.final(finalSeg))
        // Repeated callback for same range must not emit a duplicate final or question.
        session.send(.final(finalSeg))
        clock.advance(by: .milliseconds(400))
        session.send(.activity(range: Duration.seconds(2)..<Duration.milliseconds(2500), isSpeechActive: false, observedAt: detectedInstant))

        let finalEvent = await iterator.next()
        XCTAssertEqual(finalEvent, .final(finalSeg))
        let questionEvent = await iterator.next()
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

        await service.stop(generation: 2)
        let stopEvent = await iterator.next()
        XCTAssertEqual(stopEvent, .status(.stopped))
        let endEvent = await iterator.next()
        XCTAssertNil(endEvent)
        XCTAssertGreaterThanOrEqual(session.stopCount, 1)
    }

    func testSystemAudioPermissionDeniedEmitsNeedsPermissionThenFailedAndFinishes() async {
        let backend = MockAudioBackend {
            $0.systemPermission = .needsPrompt
            $0.systemRequestGranted = false
        }
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        let events = await collectAllEvents(from: stream)

        XCTAssertEqual(
            events,
            [
                .status(.checking),
                .status(.needsPermission(.systemAudio)),
                .status(.failed(.denied(.systemAudio))),
            ]
        )
        XCTAssertEqual(backend.startCallCount, 0)
    }

    func testSystemAudioPermissionGrantedAfterPromptTransitionsToListening() async {
        let backend = MockAudioBackend {
            $0.systemPermission = .needsPrompt
            $0.systemRequestGranted = true
        }
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        var iterator = stream.makeAsyncIterator()

        let s1 = await iterator.next()
        XCTAssertEqual(s1, .status(.checking))
        let s2 = await iterator.next()
        XCTAssertEqual(s2, .status(.needsPermission(.systemAudio)))
        let s3 = await iterator.next()
        XCTAssertEqual(s3, .status(.checking))
        let s4 = await iterator.next()
        XCTAssertEqual(s4, .status(.listening))

        await service.stop(generation: 2)
        let s5 = await iterator.next()
        XCTAssertEqual(s5, .status(.stopped))
        let s6 = await iterator.next()
        XCTAssertNil(s6)
    }

    func testSpeechPermissionDeniedFailsCleanly() async {
        let backend = MockAudioBackend {
            $0.speechPermission = .denied
        }
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        let events = await collectAllEvents(from: stream)
        XCTAssertEqual(
            events,
            [
                .status(.checking),
                .status(.needsPermission(.speech)),
                .status(.failed(.denied(.speech))),
            ]
        )
    }

    func testAssetDownloadProgressIncludingUnknownFractionThenListening() async {
        let backend = MockAudioBackend {
            $0.assetStatuses = [
                .needsAssets,
                .downloading(fraction: nil),
                .downloading(fraction: 0.25),
                .downloading(fraction: 0.25), // duplicate coalesced
                .downloading(fraction: 1.0),
            ]
        }
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        var iterator = stream.makeAsyncIterator()

        let a1 = await iterator.next()
        XCTAssertEqual(a1, .status(.checking))
        let a2 = await iterator.next()
        XCTAssertEqual(a2, .status(.needsAssets))
        let a3 = await iterator.next()
        XCTAssertEqual(a3, .status(.downloading(fraction: nil)))
        let a4 = await iterator.next()
        XCTAssertEqual(a4, .status(.downloading(fraction: 0.25)))
        let a5 = await iterator.next()
        XCTAssertEqual(a5, .status(.downloading(fraction: 1.0)))
        let a6 = await iterator.next()
        XCTAssertEqual(a6, .status(.listening))

        await service.stop(generation: 2)
        let a7 = await iterator.next()
        XCTAssertEqual(a7, .status(.stopped))
        let a8 = await iterator.next()
        XCTAssertNil(a8)
    }

    func testMissingAssetFailureAndUnsupportedLocaleStates() async {
        let missingAssetBackend = MockAudioBackend {
            $0.assetStatuses = [.needsAssets]
            $0.prepareFailure = .assets
        }
        let assetService = SystemAudioService(backend: missingAssetBackend)
        let assetStream = await assetService.start(generation: 1)
        let assetEvents = await collectAllEvents(from: assetStream)
        XCTAssertEqual(
            assetEvents,
            [
                .status(.checking),
                .status(.needsAssets),
                .status(.failed(.assets)),
            ]
        )

        let unsupportedBackend = MockAudioBackend {
            $0.prepareFailure = .unsupportedLocale
        }
        let unsupportedService = SystemAudioService(backend: unsupportedBackend)
        let unsupportedStream = await unsupportedService.start(generation: 1)
        let unsupportedEvents = await collectAllEvents(from: unsupportedStream)
        XCTAssertEqual(
            unsupportedEvents,
            [
                .status(.checking),
                .status(.failed(.unsupportedLocale)),
            ]
        )
    }

    func testUnexpectedStreamEndReportsCaptureFailureAndAllowsFreshRetry() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        let stream1 = await service.start(generation: 1)
        var iter1 = stream1.makeAsyncIterator()
        let e1 = await iter1.next()
        XCTAssertEqual(e1, .status(.checking))
        let e2 = await iter1.next()
        XCTAssertEqual(e2, .status(.listening))

        let session1 = try XCTUnwrap(backend.session(for: 1))
        session1.finishSignals()

        let e3 = await iter1.next()
        XCTAssertEqual(e3, .status(.failed(.capture)))
        let e4 = await iter1.next()
        XCTAssertNil(e4)
        XCTAssertGreaterThanOrEqual(session1.stopCount, 1)

        // Retry with a fresh monotonically increasing generation succeeds.
        let stream2 = await service.start(generation: 2)
        var iter2 = stream2.makeAsyncIterator()
        let r1 = await iter2.next()
        XCTAssertEqual(r1, .status(.checking))
        let r2 = await iter2.next()
        XCTAssertEqual(r2, .status(.listening))

        await service.stop(generation: 3)
        let r3 = await iter2.next()
        XCTAssertEqual(r3, .status(.stopped))
        let r4 = await iter2.next()
        XCTAssertNil(r4)
    }

    func testDiscontinuitySignalFailsSessionAndTearsDownCapture() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        var iter = stream.makeAsyncIterator()
        let d1 = await iter.next()
        XCTAssertEqual(d1, .status(.checking))
        let d2 = await iter.next()
        XCTAssertEqual(d2, .status(.listening))

        let session = try XCTUnwrap(backend.session(for: 1))
        session.send(.failure(.discontinuity))

        let d3 = await iter.next()
        XCTAssertEqual(d3, .status(.failed(.discontinuity)))
        let d4 = await iter.next()
        XCTAssertNil(d4)
        XCTAssertGreaterThanOrEqual(session.stopCount, 1)
    }

    func testGenerationFencingRejectsStaleStartAndStaleStopAndDropsLateCallbacks() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        let stream1 = await service.start(generation: 5)
        var iter1 = stream1.makeAsyncIterator()
        let g1 = await iter1.next()
        XCTAssertEqual(g1, .status(.checking))
        let g2 = await iter1.next()
        XCTAssertEqual(g2, .status(.listening))
        let session1 = try XCTUnwrap(backend.session(for: 5))

        // Stale start (<= 5) returns an immediately finished stream without disturbing generation 5.
        let staleStream = await service.start(generation: 4)
        let staleEvents = await collectAllEvents(from: staleStream)
        XCTAssertTrue(staleEvents.isEmpty)
        let equalStream = await service.start(generation: 5)
        let equalEvents = await collectAllEvents(from: equalStream)
        XCTAssertTrue(equalEvents.isEmpty)

        // Stale stop (<= 5) is ignored.
        await service.stop(generation: 5)

        // Generation 5 is still alive and delivering events.
        let seg = TranscriptSegment(text: "確認テストですか？", range: Duration.zero..<Duration.seconds(1))
        session1.send(.volatile(seg))
        let g3 = await iter1.next()
        XCTAssertEqual(g3, .volatile(seg))

        // Newer generation 6 supersedes generation 5 and closes stream1.
        let stream2 = await service.start(generation: 6)
        let g4 = await iter1.next()
        XCTAssertEqual(g4, .status(.stopped))
        let g5 = await iter1.next()
        XCTAssertNil(g5)

        var iter2 = stream2.makeAsyncIterator()
        let g6 = await iter2.next()
        XCTAssertEqual(g6, .status(.checking))
        let g7 = await iter2.next()
        XCTAssertEqual(g7, .status(.listening))

        // Late callback sent to old session1 cannot leak into generation 6.
        session1.send(.volatile(TranscriptSegment(text: "古いコールバック", range: Duration.seconds(2)..<Duration.seconds(3))))

        await service.stop(generation: 7)
        let g8 = await iter2.next()
        XCTAssertEqual(g8, .status(.stopped))
        let g9 = await iter2.next()
        XCTAssertNil(g9)
    }

    func testStopWhenAlreadyStoppedIsSafe() async {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)
        await service.stop(generation: 1)
        await service.stop(generation: 2)
        XCTAssertEqual(backend.startCallCount, 0)
    }

    func testMidSessionPermissionRevocationFailsAndTearsDown() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        var iter = stream.makeAsyncIterator()
        let p1 = await iter.next()
        XCTAssertEqual(p1, .status(.checking))
        let p2 = await iter.next()
        XCTAssertEqual(p2, .status(.listening))

        let session = try XCTUnwrap(backend.session(for: 1))
        session.send(.failure(.denied(.systemAudio)))

        let p3 = await iter.next()
        XCTAssertEqual(p3, .status(.failed(.denied(.systemAudio))))
        let p4 = await iter.next()
        XCTAssertNil(p4)
        XCTAssertGreaterThanOrEqual(session.stopCount, 1)
    }

    func testConsumerCancellationTearsDownCaptureSession() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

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
        let session = try XCTUnwrap(backend.session(for: 1))

        consumerTask.cancel()
        await consumerTask.value

        // Allow onTermination async teardown task to complete.
        for _ in 0..<50 where session.stopCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(session.stopCount, 1)
    }

    // MARK: - AudioInputBridge Conversion, Activity & Discontinuity Tests

    func testAudioInputBridgeConverts48kStereoTo16kMonoAndDetectsSpeechActivity() async throws {
        let sourceFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let targetFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )

        let bridge = AudioInputBridge(
            generation: 1,
            targetFormat: targetFormat,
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
        // Idempotent second close.
        bridge.close()

        var inputs: [AnalyzerInput] = []
        for await input in bridge.analyzerInputs {
            inputs.append(input)
        }
        XCTAssertEqual(inputs.count, 2)

        var bridgeEvents: [AudioBridgeEvent] = []
        for await event in bridge.events {
            bridgeEvents.append(event)
        }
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

    func testAudioInputBridgeReportsDiscontinuityOnLargeGapAndBackwardPTS() async throws {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let buffer = try makePCMBuffer(format: format, frameCount: 1600, amplitude: 0.05)

        // Forward gap exceeding maxForwardGapSeconds -> .discontinuity
        let gapBridge = AudioInputBridge(
            generation: 1,
            targetFormat: format,
            configuration: AudioInputBridgeConfiguration(maxForwardGapSeconds: 0.5)
        )
        gapBridge.processPCMBuffer(
            buffer,
            presentationTime: CMTime(value: 0, timescale: 16_000),
            duration: CMTime(value: 1600, timescale: 16_000)
        )
        gapBridge.processPCMBuffer(
            buffer,
            presentationTime: CMTime(value: 32_000, timescale: 16_000), // 2.0s jump
            duration: CMTime(value: 1600, timescale: 16_000)
        )

        var gapEvents: [AudioBridgeEvent] = []
        for await event in gapBridge.events {
            gapEvents.append(event)
        }
        XCTAssertEqual(gapEvents.last, .failure(.discontinuity))

        // Backward PTS -> .discontinuity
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

        var backwardEvents: [AudioBridgeEvent] = []
        for await event in backwardBridge.events {
            backwardEvents.append(event)
        }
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

        // Feed 3 contiguous buffers without draining analyzerInputs -> 3rd overflows capacity 2.
        for index in 0..<3 {
            let pts = CMTime(value: CMTimeValue(index * 1600), timescale: 16_000)
            bridge.processPCMBuffer(
                buffer,
                presentationTime: pts,
                duration: CMTime(value: 1600, timescale: 16_000)
            )
        }

        var events: [AudioBridgeEvent] = []
        for await event in bridge.events {
            events.append(event)
        }
        XCTAssertEqual(events.last, .failure(.discontinuity))
    }

    func testActionableGuidanceMetadata() {
        XCTAssertNotNil(AudioPermission.systemAudio.settingsURL)
        XCTAssertNotNil(AudioPermission.speech.settingsURL)
        XCTAssertTrue(AudioPermission.systemAudio.prePromptExplanation.contains("never uses your microphone"))
        XCTAssertNotNil(AudioStatus.failed(.denied(.systemAudio)).recoveryGuidance)
        XCTAssertNotNil(AudioStatus.failed(.assets).recoveryGuidance)
        XCTAssertNotNil(AudioStatus.failed(.capture).recoveryGuidance)
        XCTAssertEqual(AudioStatus.downloading(fraction: 0.5).userFacingSummary, "Downloading Japanese speech model (50%)")
        XCTAssertEqual(AudioStatus.downloading(fraction: nil).userFacingSummary, "Downloading Japanese speech model…")
    }

    // MARK: - M6 & M7 Regression Tests

    func testM6DelayedSilentActivityStampsDetectionFromServiceClockNotOldObservation() async throws {
        let origin = ContinuousClock().now
        let clock = FixedAudioClock(now: origin)
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend, clock: clock)

        let stream = await service.start(generation: 1)
        var iter = stream.makeAsyncIterator()
        let st1 = await iter.next()
        XCTAssertEqual(st1, .status(.checking))
        let st2 = await iter.next()
        XCTAssertEqual(st2, .status(.listening))

        let session = try XCTUnwrap(backend.session(for: 1))
        let segment = TranscriptSegment(text: "強みは何ですか？", range: Duration.zero..<Duration.seconds(2))

        let speechObservedAt = origin.advanced(by: .seconds(2))
        clock.advance(by: .seconds(2))
        session.send(.activity(range: Duration.zero..<Duration.seconds(2), isSpeechActive: true, observedAt: speechObservedAt))

        clock.advance(by: .milliseconds(100))
        session.send(.final(segment))
        let finalEvent = await iter.next()
        XCTAssertEqual(finalEvent, .final(segment))

        // Qualifying silent buffer was observed at 2.5s, but queued for 800ms before service ingests it at 3.3s.
        let silentObservedAt = origin.advanced(by: .milliseconds(2500))
        clock.advance(by: .milliseconds(1200)) // clock.now == origin + 3300ms
        let expectedDetectedAt = origin.advanced(by: .milliseconds(3300))
        session.send(.activity(range: Duration.seconds(2)..<Duration.milliseconds(2500), isSpeechActive: false, observedAt: silentObservedAt))

        let questionEvent = await iter.next()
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

        await service.stop(generation: 2)
    }

    func testM7StopRelayAndRetiredSessionsDeallocateAfterRepeatedStartsFailedStartsAndRevocation() async throws {
        // 1. Verify CaptureSessionStopRelay + ScreenCaptureAudioOutputProxy breaks the retain cycle.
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

        // 2. Verify sessions and prepared contexts deallocate across repeated starts, failed starts, and revocation.
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        // Start 1 -> superseded by Start 2 -> verify session 1 deallocates.
        let stream1 = await service.start(generation: 1)
        var iter1 = stream1.makeAsyncIterator()
        _ = await iter1.next()
        _ = await iter1.next()
        weak var weakSession1 = backend.session(for: 1)
        weak var weakPrepared1 = backend.prepared(for: 1)
        XCTAssertNotNil(weakSession1)

        // Start 2 supersedes 1.
        let stream2 = await service.start(generation: 2)
        var iter2 = stream2.makeAsyncIterator()
        _ = await iter2.next()
        _ = await iter2.next()
        weak var weakSession2 = backend.session(for: 2)

        // Trigger revocation on session 2.
        backend.session(for: 2)?.send(.failure(.denied(.systemAudio)))
        let revokedEvent = await iter2.next()
        XCTAssertEqual(revokedEvent, .status(.failed(.denied(.systemAudio))))
        let revokedEnd = await iter2.next()
        XCTAssertNil(revokedEnd)

        // Failed start on generation 3.
        backend.update { $0.startFailure = .capture }
        let stream3 = await service.start(generation: 3)
        let failedEvents = await collectAllEvents(from: stream3)
        XCTAssertEqual(failedEvents.last, .status(.failed(.capture)))

        backend.releaseStoredObjects()
        await service.stop(generation: 4)
        await Task.yield()

        XCTAssertNil(weakSession1, "Superseded capture session must deallocate")
        XCTAssertNil(weakPrepared1, "Superseded prepared context must deallocate")
        XCTAssertNil(weakSession2, "Revoked capture session must deallocate")
    }

    func testM7UnexpectedCancellationDuringPrepareAndStartEmitsActionableFailureAndAllowsRetry() async throws {
        // 1. Unexpected CancellationError during asset preparation emits .failed(.assets) and allows retry.
        let backend = MockAudioBackend {
            $0.prepareError = CancellationError()
        }
        let service = SystemAudioService(backend: backend)

        let stream1 = await service.start(generation: 1)
        let events1 = await collectAllEvents(from: stream1)
        XCTAssertEqual(events1, [.status(.checking), .status(.failed(.assets))])

        // 2. Unexpected CancellationError during capture start emits .failed(.capture) and cancels prepared context ONCE.
        backend.update {
            $0.prepareError = nil
            $0.startError = CancellationError()
        }
        let stream2 = await service.start(generation: 2)
        let events2 = await collectAllEvents(from: stream2)
        XCTAssertEqual(events2, [.status(.checking), .status(.failed(.capture))])
        XCTAssertEqual(backend.prepared(for: 2)?.cancelCount, 1)

        // 3. Typed AudioFailure during capture start also cancels prepared context strictly ONCE.
        backend.update {
            $0.startError = nil
            $0.startFailure = .capture
        }
        let stream3 = await service.start(generation: 3)
        let events3 = await collectAllEvents(from: stream3)
        XCTAssertEqual(events3, [.status(.checking), .status(.failed(.capture))])
        XCTAssertEqual(backend.prepared(for: 3)?.cancelCount, 1)

        // 4. Subsequent retry with healthy backend reaches .listening cleanly.
        backend.update { $0.startFailure = nil }
        let stream4 = await service.start(generation: 4)
        var iter4 = stream4.makeAsyncIterator()
        let r1 = await iter4.next()
        XCTAssertEqual(r1, .status(.checking))
        let r2 = await iter4.next()
        XCTAssertEqual(r2, .status(.listening))

        await service.stop(generation: 5)
        let r3 = await iter4.next()
        XCTAssertEqual(r3, .status(.stopped))
    }

    func testM7SingleTeardownOwnerCancelsAnalyzerOnceAcrossPreparedAndSessionOnStartupFailure() async throws {
        final class SharedAnalyzerCounter: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)
            var count: Int { lock.withLock { $0 } }
            func increment() { lock.withLock { $0 += 1 } }
        }

        final class SharedPreparedContext: PreparedTranscriptionContext, @unchecked Sendable {
            let teardown: AnalyzerTeardownOwner
            init(teardown: AnalyzerTeardownOwner) {
                self.teardown = teardown
            }
            func cancel() async {
                await teardown.cancelIfNeeded()
            }
        }

        final class SharedCaptureSession: AudioCaptureSession, @unchecked Sendable {
            let signals: AsyncStream<LiveTranscriptSignal>
            private let teardown: AnalyzerTeardownOwner
            init(teardown: AnalyzerTeardownOwner) {
                self.teardown = teardown
                let (stream, continuation) = AsyncStream.makeStream(of: LiveTranscriptSignal.self)
                continuation.finish()
                self.signals = stream
            }
            func stop() async {
                await teardown.cancelIfNeeded()
            }
        }

        final class StartupFailingBackend: AudioPipelineBackend, @unchecked Sendable {
            private struct Box {
                var startError: Error?
                var counters: [UInt64: SharedAnalyzerCounter] = [:]
            }

            private let lock = OSAllocatedUnfairLock<Box>(initialState: Box())

            func setStartError(_ error: Error?) {
                lock.withLock { $0.startError = error }
            }

            func cancelCount(for generation: UInt64) -> Int? {
                lock.withLock { $0.counters[generation]?.count }
            }

            func checkSystemAudioPermission() async -> AudioPermissionCheckResult { .granted }
            func requestSystemAudioPermission() async -> Bool { true }
            func checkSpeechPermission() async -> AudioPermissionCheckResult { .granted }
            func requestSpeechPermission() async -> Bool { true }

            func prepareTranscriptionAndAssets(
                generation: UInt64,
                onStatus: @escaping @Sendable (AudioStatus) -> Void
            ) async throws -> any PreparedTranscriptionContext {
                let counter = SharedAnalyzerCounter()
                lock.withLock { $0.counters[generation] = counter }
                let teardown = AnalyzerTeardownOwner {
                    counter.increment()
                }
                return SharedPreparedContext(teardown: teardown)
            }

            func startCaptureSession(
                generation: UInt64,
                prepared: any PreparedTranscriptionContext
            ) async throws -> any AudioCaptureSession {
                guard let context = prepared as? SharedPreparedContext else {
                    throw AudioFailure.analysis
                }
                // Mirror production backend: call session.stop() before throwing on startup failure.
                let session = SharedCaptureSession(teardown: context.teardown)
                await session.stop()
                if let error = lock.withLock({ $0.startError }) {
                    throw error
                }
                throw AudioFailure.capture
            }
        }

        let backend = StartupFailingBackend()
        let service = SystemAudioService(backend: backend)

        // 1. Typed AudioFailure during start: session.stop() and service prepared.cancel() share one owner.
        backend.setStartError(AudioFailure.capture)
        let stream1 = await service.start(generation: 1)
        let events1 = await collectAllEvents(from: stream1)
        XCTAssertEqual(events1, [.status(.checking), .status(.failed(.capture))])
        XCTAssertEqual(backend.cancelCount(for: 1), 1)

        // 2. Unexpected CancellationError during start: still exactly one analyzer cancellation.
        backend.setStartError(CancellationError())
        let stream2 = await service.start(generation: 2)
        let events2 = await collectAllEvents(from: stream2)
        XCTAssertEqual(events2, [.status(.checking), .status(.failed(.capture))])
        XCTAssertEqual(backend.cancelCount(for: 2), 1)
    }
}
