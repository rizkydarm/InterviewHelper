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
        private let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

        var wasCancelled: Bool {
            cancelledFlag.withLock { $0 }
        }

        func cancel() async {
            cancelledFlag.withLock { $0 = true }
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
            var startFailure: AudioFailure?
            var sessionsByGeneration: [UInt64: FakeCaptureSession] = [:]
            var preparedByGeneration: [UInt64: FakePreparedContext] = [:]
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
            let (statuses, failure) = lock.withLock { ($0.assetStatuses, $0.prepareFailure) }
            for status in statuses {
                onStatus(status)
            }
            if let failure {
                throw failure
            }
            let context = FakePreparedContext()
            lock.withLock { $0.preparedByGeneration[generation] = context }
            return context
        }

        func startCaptureSession(
            generation: UInt64,
            prepared: any PreparedTranscriptionContext
        ) async throws -> any AudioCaptureSession {
            let failure = lock.withLock { $0.startFailure }
            if let failure {
                throw failure
            }
            let session = FakeCaptureSession()
            lock.withLock {
                $0.startCallCount += 1
                $0.sessionsByGeneration[generation] = session
            }
            return session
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
        let v1 = TranscriptSegment(text: "月面図書館では", range: .zero..<.seconds(1))
        session.send(.volatile(v1))
        session.send(.volatile(v1))
        let v2 = TranscriptSegment(text: "月面図書館ではどんな工夫を", range: .zero..<.milliseconds(1500))
        session.send(.volatile(v2))

        let volatile1 = await iterator.next()
        XCTAssertEqual(volatile1, .volatile(v1))
        let volatile2 = await iterator.next()
        XCTAssertEqual(volatile2, .volatile(v2))

        // Active audio followed by finalized question + 500ms silent audio emits .final then .questionEnd.
        let finalSeg = TranscriptSegment(
            text: "月面図書館ではどんな工夫をしましたか？",
            range: .zero..<.seconds(2)
        )
        let speechEndInstant = origin.advanced(by: .seconds(2))
        let detectedInstant = origin.advanced(by: .milliseconds(2500))

        session.send(.activity(range: .zero..<.seconds(2), isSpeechActive: true, observedAt: speechEndInstant))
        clock.advance(by: .milliseconds(2100))
        session.send(.final(finalSeg))
        // Repeated callback for same range must not emit a duplicate final or question.
        session.send(.final(finalSeg))
        session.send(.activity(range: .seconds(2)..<.milliseconds(2500), isSpeechActive: false, observedAt: detectedInstant))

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
        let stoppedEvent = await iterator.next()
        XCTAssertEqual(stoppedEvent, .status(.stopped))
        let finishedEvent = await iterator.next()
        XCTAssertNil(finishedEvent)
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

        let e1 = await iterator.next()
        XCTAssertEqual(e1, .status(.checking))
        let e2 = await iterator.next()
        XCTAssertEqual(e2, .status(.needsPermission(.systemAudio)))
        let e3 = await iterator.next()
        XCTAssertEqual(e3, .status(.checking))
        let e4 = await iterator.next()
        XCTAssertEqual(e4, .status(.listening))

        await service.stop(generation: 2)
        let e5 = await iterator.next()
        XCTAssertEqual(e5, .status(.stopped))
        let e6 = await iterator.next()
        XCTAssertNil(e6)
    }

    func testSpeechPermissionDeniedFailsCleanly() async {
        let backend = MockAudioBackend {
            $0.speechPermission = .denied
        }
        let service = SystemAudioService(backend: backend)

        let events = await collectAllEvents(from: await service.start(generation: 1))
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

        let e1 = await iterator.next()
        XCTAssertEqual(e1, .status(.checking))
        let e2 = await iterator.next()
        XCTAssertEqual(e2, .status(.needsAssets))
        let e3 = await iterator.next()
        XCTAssertEqual(e3, .status(.downloading(fraction: nil)))
        let e4 = await iterator.next()
        XCTAssertEqual(e4, .status(.downloading(fraction: 0.25)))
        let e5 = await iterator.next()
        XCTAssertEqual(e5, .status(.downloading(fraction: 1.0)))
        let e6 = await iterator.next()
        XCTAssertEqual(e6, .status(.listening))

        await service.stop(generation: 2)
        let e7 = await iterator.next()
        XCTAssertEqual(e7, .status(.stopped))
        let e8 = await iterator.next()
        XCTAssertNil(e8)
    }

    func testMissingAssetFailureAndUnsupportedLocaleStates() async {
        let missingAssetBackend = MockAudioBackend {
            $0.assetStatuses = [.needsAssets]
            $0.prepareFailure = .assets
        }
        let assetService = SystemAudioService(backend: missingAssetBackend)
        let assetEvents = await collectAllEvents(from: await assetService.start(generation: 1))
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
        let unsupportedEvents = await collectAllEvents(from: await unsupportedService.start(generation: 1))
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
        let s1e1 = await iter1.next()
        XCTAssertEqual(s1e1, .status(.checking))
        let s1e2 = await iter1.next()
        XCTAssertEqual(s1e2, .status(.listening))

        let session1 = try XCTUnwrap(backend.session(for: 1))
        session1.finishSignals()

        let s1e3 = await iter1.next()
        XCTAssertEqual(s1e3, .status(.failed(.capture)))
        let s1e4 = await iter1.next()
        XCTAssertNil(s1e4)
        XCTAssertGreaterThanOrEqual(session1.stopCount, 1)

        // Retry with a fresh monotonically increasing generation succeeds.
        let stream2 = await service.start(generation: 2)
        var iter2 = stream2.makeAsyncIterator()
        let s2e1 = await iter2.next()
        XCTAssertEqual(s2e1, .status(.checking))
        let s2e2 = await iter2.next()
        XCTAssertEqual(s2e2, .status(.listening))

        await service.stop(generation: 3)
        let s2e3 = await iter2.next()
        XCTAssertEqual(s2e3, .status(.stopped))
        let s2e4 = await iter2.next()
        XCTAssertNil(s2e4)
    }

    func testDiscontinuitySignalFailsSessionAndTearsDownCapture() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        let stream = await service.start(generation: 1)
        var iter = stream.makeAsyncIterator()
        let e1 = await iter.next()
        XCTAssertEqual(e1, .status(.checking))
        let e2 = await iter.next()
        XCTAssertEqual(e2, .status(.listening))

        let session = try XCTUnwrap(backend.session(for: 1))
        session.send(.failure(.discontinuity))

        let e3 = await iter.next()
        XCTAssertEqual(e3, .status(.failed(.discontinuity)))
        let e4 = await iter.next()
        XCTAssertNil(e4)
        XCTAssertGreaterThanOrEqual(session.stopCount, 1)
    }

    func testGenerationFencingRejectsStaleStartAndStaleStopAndDropsLateCallbacks() async throws {
        let backend = MockAudioBackend()
        let service = SystemAudioService(backend: backend)

        let stream1 = await service.start(generation: 5)
        var iter1 = stream1.makeAsyncIterator()
        let g1e1 = await iter1.next()
        XCTAssertEqual(g1e1, .status(.checking))
        let g1e2 = await iter1.next()
        XCTAssertEqual(g1e2, .status(.listening))
        let session1 = try XCTUnwrap(backend.session(for: 5))

        // Stale start (<= 5) returns an immediately finished stream without disturbing generation 5.
        let staleEvents = await collectAllEvents(from: await service.start(generation: 4))
        XCTAssertTrue(staleEvents.isEmpty)
        let equalEvents = await collectAllEvents(from: await service.start(generation: 5))
        XCTAssertTrue(equalEvents.isEmpty)

        // Stale stop (<= 5) is ignored.
        await service.stop(generation: 5)

        // Generation 5 is still alive and delivering events.
        let seg = TranscriptSegment(text: "確認テストですか？", range: .zero..<.seconds(1))
        session1.send(.volatile(seg))
        let g1e3 = await iter1.next()
        XCTAssertEqual(g1e3, .volatile(seg))

        // Newer generation 6 supersedes generation 5 and closes stream1.
        let stream2 = await service.start(generation: 6)
        let g1e4 = await iter1.next()
        XCTAssertEqual(g1e4, .status(.stopped))
        let g1e5 = await iter1.next()
        XCTAssertNil(g1e5)

        var iter2 = stream2.makeAsyncIterator()
        let g2e1 = await iter2.next()
        XCTAssertEqual(g2e1, .status(.checking))
        let g2e2 = await iter2.next()
        XCTAssertEqual(g2e2, .status(.listening))

        // Late callback sent to old session1 cannot leak into generation 6.
        session1.send(.volatile(TranscriptSegment(text: "古いコールバック", range: .seconds(2)..<.seconds(3))))

        await service.stop(generation: 7)
        let g2e3 = await iter2.next()
        XCTAssertEqual(g2e3, .status(.stopped))
        let g2e4 = await iter2.next()
        XCTAssertNil(g2e4)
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
        let e1 = await iter.next()
        XCTAssertEqual(e1, .status(.checking))
        let e2 = await iter.next()
        XCTAssertEqual(e2, .status(.listening))

        let session = try XCTUnwrap(backend.session(for: 1))
        session.send(.failure(.denied(.systemAudio)))

        let e3 = await iter.next()
        XCTAssertEqual(e3, .status(.failed(.denied(.systemAudio))))
        let e4 = await iter.next()
        XCTAssertNil(e4)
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
}
