import Foundation
import XCTest
@testable import NoteCore

final class STTContractsTests: XCTestCase {
    private actor FakeSTTSession: STTSession {
        let providerID: STTProviderID
        let generation: UInt64
        let requiredPCMFormat: STTPCMFormat
        let events: AsyncThrowingStream<STTTranscriptEvent, Error>

        private let continuation: AsyncThrowingStream<STTTranscriptEvent, Error>.Continuation
        private var isFinished = false
        private var isCancelled = false
        private var appendedChunks: [STTPCMChunk] = []
        private let firstAppendDelay: Duration
        private let onChunk: @Sendable (STTPCMChunk, Int) -> [STTTranscriptEvent]
        private let onFinish: @Sendable () -> [STTTranscriptEvent]

        init(
            providerID: STTProviderID = .tinyASR,
            generation: UInt64,
            requiredPCMFormat: STTPCMFormat = .tinyASR16kMonoFloat32,
            firstAppendDelay: Duration = .zero,
            onChunk: @escaping @Sendable (STTPCMChunk, Int) -> [STTTranscriptEvent] = { _, _ in [] },
            onFinish: @escaping @Sendable () -> [STTTranscriptEvent] = { [] }
        ) {
            self.providerID = providerID
            self.generation = generation
            self.requiredPCMFormat = requiredPCMFormat
            self.firstAppendDelay = firstAppendDelay
            self.onChunk = onChunk
            self.onFinish = onFinish
            let (stream, cont) = AsyncThrowingStream.makeStream(of: STTTranscriptEvent.self)
            self.events = stream
            self.continuation = cont
        }

        func append(_ chunk: STTPCMChunk) async throws {
            guard !isFinished, !isCancelled else { return }
            guard chunk.generation == generation else {
                throw STTProviderError.generationMismatch(expected: generation, actual: chunk.generation)
            }
            guard chunk.format == requiredPCMFormat, chunk.hasValidByteCount else {
                throw STTProviderError.invalidAudioFormat
            }
            if appendedChunks.isEmpty, firstAppendDelay > .zero {
                try await Task.sleep(for: firstAppendDelay)
            }
            appendedChunks.append(chunk)
            let emitted = onChunk(chunk, appendedChunks.count)
            for event in emitted {
                continuation.yield(event)
            }
        }

        func finish() async throws {
            guard !isFinished, !isCancelled else { return }
            isFinished = true
            for event in onFinish() {
                continuation.yield(event)
            }
            continuation.finish()
        }

        func cancel() async {
            guard !isCancelled else { return }
            isCancelled = true
            continuation.finish()
        }

        func receivedChunkCount() -> Int {
            appendedChunks.count
        }
    }

    private struct TestTimeoutError: Error, LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    private final class TimeoutGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var timerTask: Task<Void, Never>?

        func claimResumeAndTakeTimer() -> (shouldResume: Bool, timer: Task<Void, Never>?) {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return (false, nil) }
            resumed = true
            let timer = timerTask
            timerTask = nil
            return (true, timer)
        }

        func claimTimeout() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return false }
            resumed = true
            timerTask = nil
            return true
        }

        func attachTimer(_ timer: Task<Void, Never>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if resumed {
                return true
            }
            timerTask = timer
            return false
        }
    }

    private func withTimeout<T: Sendable>(
        _ timeout: Duration = .seconds(5),
        description: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate()
        return try await withCheckedThrowingContinuation { continuation in
            let workTask = Task<Void, Never> {
                let result: Result<T, Error>
                do {
                    result = .success(try await operation())
                } catch {
                    result = .failure(error)
                }
                let action = gate.claimResumeAndTakeTimer()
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
                if gate.claimTimeout() {
                    workTask.cancel()
                    continuation.resume(
                        throwing: TestTimeoutError(
                            description: "Timed out after \(timeout) waiting for \(description)"
                        )
                    )
                }
            }

            if gate.attachTimer(timerTask) {
                timerTask.cancel()
            }
        }
    }

    func testPCMChunkRoundTripsOwnedFloat32SamplesAndRMS() throws {
        let anchor = ContinuousClock().now
        let activeSamples = [Float](repeating: 0.25, count: 1600)
        let chunk = STTPCMChunk.float32Mono(
            generation: 3,
            sampleRate: 16_000,
            samples: activeSamples,
            streamTime: .milliseconds(500),
            monotonicAnchor: anchor
        )

        XCTAssertTrue(chunk.hasValidByteCount)
        XCTAssertEqual(chunk.expectedByteCount, 1600 * 4)
        XCTAssertEqual(chunk.streamRange, Duration.milliseconds(500)..<Duration.milliseconds(600))
        XCTAssertEqual(chunk.monoFloat32Samples(), activeSamples)
        XCTAssertEqual(chunk.computeRMS(), 0.25, accuracy: 0.0001)

        let silentChunk = STTPCMChunk.float32Mono(
            generation: 3,
            sampleRate: 16_000,
            samples: [Float](repeating: 0.0, count: 1600),
            streamTime: .milliseconds(600),
            monotonicAnchor: anchor.advanced(by: .milliseconds(100))
        )
        XCTAssertEqual(silentChunk.computeRMS(), 0.0, accuracy: 0.0001)
    }

    func testReplayHarnessPipesTimestampedPCMThroughSessionAndQuestionDetector() async throws {
        let origin = ContinuousClock().now
        let activeSamples = [Float](repeating: 0.2, count: 16_000) // 1.0s active speech
        let silentSamples = [Float](repeating: 0.0, count: 16_000) // 1.0s silence

        let chunks = [
            STTPCMChunk.float32Mono(
                generation: 9,
                samples: activeSamples,
                streamTime: .zero,
                monotonicAnchor: origin.advanced(by: .seconds(1))
            ),
            STTPCMChunk.float32Mono(
                generation: 9,
                samples: silentSamples,
                streamTime: .seconds(1),
                monotonicAnchor: origin.advanced(by: .seconds(2))
            ),
        ]

        let session = FakeSTTSession(
            generation: 9,
            onChunk: { chunk, index in
                if index == 1 {
                    return [
                        STTTranscriptEvent(
                            generation: chunk.generation,
                            segmentID: 1,
                            range: Duration.zero..<Duration.seconds(1),
                            text: "志望動機を",
                            isFinal: false
                        ),
                    ]
                }
                return []
            },
            onFinish: {
                [
                    // Include a stale-generation event and a duplicate final to verify filtering.
                    STTTranscriptEvent(
                        generation: 8,
                        segmentID: 99,
                        range: Duration.zero..<Duration.seconds(1),
                        text: "古い世代のテキストですか？",
                        isFinal: true
                    ),
                    STTTranscriptEvent(
                        generation: 9,
                        segmentID: 1,
                        range: Duration.zero..<Duration.seconds(1),
                        text: "志望動機を教えてください。",
                        isFinal: true
                    ),
                    STTTranscriptEvent(
                        generation: 9,
                        segmentID: 1,
                        range: Duration.zero..<Duration.seconds(1),
                        text: "志望動機を教えてください。",
                        isFinal: true
                    ),
                ]
            }
        )

        let result = try await withTimeout(description: "STTReplayHarness.replay") {
            try await STTReplayHarness.replay(chunks: chunks, through: session)
        }
        XCTAssertEqual(result.partials.count, 1)
        XCTAssertEqual(result.finals.count, 1)
        XCTAssertEqual(result.finals[0].text, "志望動機を教えてください。")
        XCTAssertEqual(result.detectedQuestions.count, 1)
        XCTAssertEqual(result.detectedQuestions[0].segment.text, "志望動機を教えてください。")
    }

    func testReplayHarnessPreservesCaptureAnchorsDuringSlowAppend() async throws {
        let origin = ContinuousClock().now
        let chunks = [
            STTPCMChunk.float32Mono(
                generation: 1,
                samples: [Float](repeating: 0.2, count: 1_600),
                streamTime: .zero,
                monotonicAnchor: origin
            ),
            STTPCMChunk.float32Mono(
                generation: 1,
                samples: [Float](repeating: 0.2, count: 1_600),
                streamTime: .milliseconds(100),
                monotonicAnchor: origin + .milliseconds(100)
            ),
            STTPCMChunk.float32Mono(
                generation: 1,
                samples: [Float](repeating: 0, count: 8_000),
                streamTime: .milliseconds(200),
                monotonicAnchor: origin + .milliseconds(700)
            ),
        ]
        let session = FakeSTTSession(
            generation: 1,
            firstAppendDelay: .milliseconds(1200),
            onChunk: { chunk, index in
                guard index == 2 else { return [] }
                return [
                    STTTranscriptEvent(
                        generation: chunk.generation,
                        segmentID: 1,
                        range: .zero..<Duration.milliseconds(200),
                        text: "月面図書館ではどんな工夫をしましたか？",
                        isFinal: true
                    ),
                ]
            }
        )

        let result = try await withTimeout(description: "replay with a slow first append") {
            try await STTReplayHarness.replay(chunks: chunks, through: session)
        }

        XCTAssertEqual(result.detectedQuestions.count, 1)
        let question = try XCTUnwrap(result.detectedQuestions.first)
        XCTAssertGreaterThanOrEqual(question.speechEnd.duration(to: question.detectedEnd), .milliseconds(1100))
    }

    func testStalledTranscriptConsumerCoalescesPreviewsAndDrainsBeforeTerminal() async throws {
        let queue = BoundedTranscriptQueue<String>(capacity: 3)
        XCTAssertTrue(queue.yield("obsolete", previewID: 1))
        XCTAssertTrue(queue.yield("current", previewID: 1))
        XCTAssertTrue(queue.yield("second segment", previewID: 2))
        XCTAssertTrue(queue.yield("first final"))
        XCTAssertFalse(queue.yield("overflowing final"))
        queue.finish(throwing: STTProviderError.discontinuity)

        try await withTimeout(description: "drain stalled transcript queue") {
            var iterator = queue.events.makeAsyncIterator()
            for expected in ["current", "second segment", "first final"] {
                let actual = try await iterator.next()
                XCTAssertEqual(actual, expected)
            }
            do {
                _ = try await iterator.next()
                XCTFail("Overflow must be visible at termination")
            } catch let error as STTProviderError {
                XCTAssertEqual(error, .discontinuity)
            }
        }
    }

    func testReplayMatchesLiveDetectorAcrossMoreThanOneMinute() async throws {
        try await withTimeout(description: "interleaved multi-turn trace") {
            let config = QuestionDetector.Configuration()
            let replay = STTReplayHarness.ReplayDetector(generation: 1, configuration: config)
            var live = QuestionDetector(configuration: config)
            var liveQuestions: [DetectedQuestion] = []
            let origin = ContinuousClock().now

            for index in 0..<8 {
                let offset = Duration.seconds(index * 10)
                let speech = offset..<(offset + .seconds(1))
                let silence = speech.upperBound..<(speech.upperBound + .milliseconds(600))
                let speechObserved = origin + speech.upperBound
                let silenceObserved = origin + silence.upperBound
                let finalObserved = speechObserved + .milliseconds(index.isMultiple(of: 2) ? 200 : 800)

                await replay.activity(speech, isSpeechActive: true, observedAt: speechObserved, detectedAt: speechObserved)
                liveQuestions += live.ingestAudioActivityBatch(
                    range: speech, isSpeechActive: true, observedAt: speechObserved, detectedAt: speechObserved
                )

                let final = STTTranscriptEvent(
                    generation: 1, segmentID: UInt64(index + 1), range: speech,
                    text: "質問\(index)に答えてください。", isFinal: true
                )
                if finalObserved < silenceObserved {
                    await replay.transcript(final, at: finalObserved)
                    if let question = live.ingestFinalOutcome(final.transcriptSegment, at: finalObserved).detectedQuestion {
                        liveQuestions.append(question)
                    }
                }
                await replay.activity(silence, isSpeechActive: false, observedAt: silenceObserved, detectedAt: silenceObserved)
                liveQuestions += live.ingestAudioActivityBatch(
                    range: silence, isSpeechActive: false, observedAt: silenceObserved, detectedAt: silenceObserved
                )
                if finalObserved > silenceObserved {
                    await replay.transcript(final, at: finalObserved)
                    if let question = live.ingestFinalOutcome(final.transcriptSegment, at: finalObserved).detectedQuestion {
                        liveQuestions.append(question)
                    }
                }
            }

            let result = await replay.result
            XCTAssertEqual(result.finals.count, 8)
            XCTAssertEqual(result.detectedQuestions.count, 8)
            XCTAssertEqual(result.detectedQuestions, liveQuestions)
        }
    }

    func testReplayCancelsSessionWhenChunkHasWrongGeneration() async throws {
        let origin = ContinuousClock().now
        let wrongGenChunk = STTPCMChunk.float32Mono(
            generation: 99,
            samples: [Float](repeating: 0.1, count: 160),
            streamTime: .zero,
            monotonicAnchor: origin
        )
        let session = FakeSTTSession(generation: 1)

        do {
            _ = try await withTimeout(description: "STTReplayHarness wrong generation error") {
                try await STTReplayHarness.replay(chunks: [wrongGenChunk], through: session)
            }
            XCTFail("Expected generation mismatch error")
        } catch let error as STTProviderError {
            XCTAssertEqual(error, .generationMismatch(expected: 1, actual: 99))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
