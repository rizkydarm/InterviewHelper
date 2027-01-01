import Foundation

/// Identifies an on-device speech-to-text provider implementation.
public enum STTProviderID: String, Sendable, Equatable, Hashable, Codable {
    case apple
    case tinyASR
}

/// Linear PCM sample encoding shared across capture and STT providers.
public enum STTSampleFormat: String, Sendable, Equatable, Hashable, Codable {
    case float32
    case int16
    case int32

    public var bytesPerSample: Int {
        switch self {
        case .float32:
            return MemoryLayout<Float>.size
        case .int16:
            return MemoryLayout<Int16>.size
        case .int32:
            return MemoryLayout<Int32>.size
        }
    }
}

/// Provider-agnostic PCM audio format descriptor.
public struct STTPCMFormat: Sendable, Equatable, Hashable, Codable {
    public let sampleRate: Double
    public let channelCount: Int
    public let sampleFormat: STTSampleFormat
    public let isInterleaved: Bool

    public init(
        sampleRate: Double,
        channelCount: Int,
        sampleFormat: STTSampleFormat,
        isInterleaved: Bool
    ) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.sampleFormat = sampleFormat
        self.isInterleaved = isInterleaved
    }

    public var bytesPerSample: Int {
        sampleFormat.bytesPerSample
    }

    public var bytesPerFrame: Int {
        bytesPerSample * max(0, channelCount)
    }

    public var isValid: Bool {
        sampleRate.isFinite && sampleRate > 0 && channelCount > 0
    }

    /// Required input format for tinyASR (`float32`, mono, 16 kHz, non-interleaved).
    public static let tinyASR16kMonoFloat32 = STTPCMFormat(
        sampleRate: 16_000,
        channelCount: 1,
        sampleFormat: .float32,
        isInterleaved: false
    )
}

/// Owned, timestamped PCM audio chunk passed in order from capture to an `STTSession`.
///
/// Layout of `data`:
/// - Mono or interleaved multi-channel: `frameCount * channelCount * bytesPerSample` bytes.
/// - Non-interleaved multi-channel: `channelCount` contiguous planar channel buffers,
///   each `frameCount * bytesPerSample` bytes.
@available(macOS 13.0, *)
public struct STTPCMChunk: Sendable, Equatable {
    public let generation: UInt64
    public let format: STTPCMFormat
    public let frameCount: Int
    public let streamTime: Duration
    public let duration: Duration
    public let monotonicAnchor: ContinuousClock.Instant
    public let data: Data

    public init(
        generation: UInt64,
        format: STTPCMFormat,
        frameCount: Int,
        streamTime: Duration,
        duration: Duration,
        monotonicAnchor: ContinuousClock.Instant,
        data: Data
    ) {
        self.generation = generation
        self.format = format
        self.frameCount = frameCount
        self.streamTime = streamTime
        self.duration = duration
        self.monotonicAnchor = monotonicAnchor
        self.data = data
    }

    public var expectedByteCount: Int {
        max(0, frameCount) * format.bytesPerFrame
    }

    public var hasValidByteCount: Bool {
        frameCount >= 0 && format.isValid && data.count == expectedByteCount
    }

    public var streamRange: Range<Duration> {
        let lower = max(.zero, streamTime)
        let upper = lower + max(.zero, duration)
        return lower..<upper
    }

    /// Convenience builder for owned 16 kHz mono float32 PCM slices (tinyASR native format & replay tests).
    public static func float32Mono(
        generation: UInt64,
        sampleRate: Double = 16_000,
        samples: [Float],
        streamTime: Duration,
        monotonicAnchor: ContinuousClock.Instant
    ) -> STTPCMChunk {
        let format = STTPCMFormat(
            sampleRate: sampleRate,
            channelCount: 1,
            sampleFormat: .float32,
            isInterleaved: false
        )
        let data = samples.withUnsafeBufferPointer { buffer -> Data in
            guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else {
                return Data()
            }
            return Data(bytes: baseAddress, count: buffer.count * MemoryLayout<Float>.size)
        }
        let durationMicros: Int64
        if sampleRate.isFinite, sampleRate > 0 {
            durationMicros = Int64(((Double(samples.count) / sampleRate) * 1_000_000.0).rounded())
        } else {
            durationMicros = 0
        }
        return STTPCMChunk(
            generation: generation,
            format: format,
            frameCount: samples.count,
            streamTime: streamTime,
            duration: .microseconds(max(0, durationMicros)),
            monotonicAnchor: monotonicAnchor,
            data: data
        )
    }

    /// Extracts an owned `[Float]` array when the chunk is valid mono float32 PCM.
    public func monoFloat32Samples() -> [Float]? {
        guard format.sampleFormat == .float32,
              format.channelCount == 1,
              hasValidByteCount
        else {
            return nil
        }
        guard frameCount > 0 else {
            return []
        }
        var samples = [Float](repeating: 0, count: frameCount)
        _ = samples.withUnsafeMutableBytes { destination in
            data.copyBytes(to: destination)
        }
        return samples
    }

    /// Computes linear RMS energy across all samples for replay/activity estimation.
    public func computeRMS() -> Float {
        guard frameCount > 0, hasValidByteCount else {
            return 0.0
        }

        let sampleCount = frameCount * format.channelCount
        guard sampleCount > 0 else {
            return 0.0
        }

        var sumSquares = 0.0
        var validCount = 0

        switch format.sampleFormat {
        case .float32:
            var values = [Float](repeating: 0, count: sampleCount)
            _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            for value in values {
                let sample = Double(value)
                if sample.isFinite {
                    sumSquares += sample * sample
                    validCount += 1
                }
            }
        case .int16:
            let scale = 1.0 / 32768.0
            var values = [Int16](repeating: 0, count: sampleCount)
            _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            for value in values {
                let sample = Double(value) * scale
                sumSquares += sample * sample
                validCount += 1
            }
        case .int32:
            let scale = 1.0 / 2_147_483_648.0
            var values = [Int32](repeating: 0, count: sampleCount)
            _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            for value in values {
                let sample = Double(value) * scale
                sumSquares += sample * sample
                validCount += 1
            }
        }

        guard validCount > 0 else {
            return 0.0
        }
        return Float((sumSquares / Double(validCount)).squareRoot())
    }
}

/// Provider-level OS permission required before transcription can start.
public enum STTPermissionKind: String, Sendable, Equatable, Hashable {
    case speech
}

/// Passive readiness state returned by an `STTProvider` for a requested locale.
public enum STTReadiness: Sendable, Equatable {
    case ready
    case needsPermission(STTPermissionKind)
    case permissionDenied(STTPermissionKind)
    case unsupportedLocale
    case assetsMissing
    case assetsInvalid(reason: String)
    case downloading(fraction: Double?)
}

/// Distinct, actionable failure outcomes produced by an `STTProvider` or `STTSession`.
public enum STTProviderError: Error, Sendable, Equatable {
    case permissionDenied(STTPermissionKind)
    case unsupportedLocale
    case assetsMissing
    case assetsInvalid(reason: String)
    case initializationFailed(reason: String)
    case runtimeFailure(reason: String)
    case discontinuity
    case invalidAudioFormat
    case generationMismatch(expected: UInt64, actual: UInt64)
}

/// Generation-scoped transcript update emitted by an `STTSession`.
/// A partial event replaces the preview for `segmentID`; a final event is emitted at most once per `segmentID`.
@available(macOS 13.0, *)
public struct STTTranscriptEvent: Sendable, Equatable {
    public let generation: UInt64
    public let segmentID: UInt64
    public let range: Range<Duration>
    public let text: String
    public let isFinal: Bool

    public init(
        generation: UInt64,
        segmentID: UInt64,
        range: Range<Duration>,
        text: String,
        isFinal: Bool
    ) {
        self.generation = generation
        self.segmentID = segmentID
        self.range = range
        self.text = text
        self.isFinal = isFinal
    }

    public var transcriptSegment: TranscriptSegment {
        TranscriptSegment(text: text, range: range)
    }
}

/// Active, generation-scoped speech-to-text decoding session.
///
/// Semantics:
/// - `append(_:)` accepts owned timestamped PCM chunks in stream order.
/// - `events` exposes one async throwing stream of partial and final transcript updates.
/// - `finish()` drains pending audio and finals on orderly completion; idempotent.
/// - `cancel()` discards pending work and frees resources after in-flight processing returns; idempotent.
@available(macOS 13.0, *)
public protocol STTSession: Sendable {
    var providerID: STTProviderID { get }
    var generation: UInt64 { get }
    var requiredPCMFormat: STTPCMFormat { get }
    var events: AsyncThrowingStream<STTTranscriptEvent, Error> { get }

    func append(_ chunk: STTPCMChunk) async throws
    func finish() async throws
    func cancel() async
}

/// On-device speech-to-text provider factory and readiness boundary.
///
/// Asset installation is always a separate explicit action (`installAssets`); `createSession`
/// never implicitly initiates network downloads.
@available(macOS 13.0, *)
public protocol STTProvider: Sendable {
    var id: STTProviderID { get }
    var displayName: String { get }

    func readiness(for localeIdentifier: String) async -> STTReadiness
    func requestPermissionIfNeeded(for localeIdentifier: String) async -> Bool
    func installAssets(
        for localeIdentifier: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws
    func createSession(
        generation: UInt64,
        localeIdentifier: String
    ) async throws -> any STTSession
}

/// Timestamped replay output produced by `STTReplayHarness` for deterministic provider evaluation
/// (FLEURS / fictional mensetsu fixtures and contract verification).
@available(macOS 13.0, *)
public struct STTReplayResult: Sendable, Equatable {
    public let partials: [STTTranscriptEvent]
    public let finals: [STTTranscriptEvent]
    public let detectedQuestions: [DetectedQuestion]

    public init(
        partials: [STTTranscriptEvent],
        finals: [STTTranscriptEvent],
        detectedQuestions: [DetectedQuestion]
    ) {
        self.partials = partials
        self.finals = finals
        self.detectedQuestions = detectedQuestions
    }
}

/// Portable, deterministic timestamped replay path that feeds owned PCM chunks into any
/// `STTSession` and routes finalized text + RMS audio activity through the shared `QuestionDetector`.
@available(macOS 13.0, *)
public enum STTReplayHarness {
    public static func replay(
        chunks: [STTPCMChunk],
        through session: any STTSession,
        detectorConfiguration: QuestionDetector.Configuration = QuestionDetector.Configuration(),
        speechRMSThreshold: Float = 0.008
    ) async throws -> STTReplayResult {
        let clock = ContinuousClock()
        let start = clock.now
        let firstAnchor = chunks.first?.monotonicAnchor ?? start
        let detector = ReplayDetector(generation: session.generation, configuration: detectorConfiguration)
        let collector = Task {
            for try await event in session.events {
                await detector.transcript(event)
            }
        }

        do {
            let (capturedChunks, capture) = AsyncStream.makeStream(of: STTPCMChunk.self)
            async let captureTask: Void = {
                defer { capture.finish() }
                for chunk in chunks {
                    // Keep capture on the fixture timeline while decoding drains the queued PCM.
                    let observedAt = start + firstAnchor.duration(to: chunk.monotonicAnchor)
                    try await clock.sleep(until: observedAt)
                    await detector.activity(
                        chunk.streamRange,
                        isSpeechActive: chunk.computeRMS() >= speechRMSThreshold,
                        observedAt: observedAt
                    )
                    capture.yield(STTPCMChunk(
                        generation: chunk.generation,
                        format: chunk.format,
                        frameCount: chunk.frameCount,
                        streamTime: chunk.streamTime,
                        duration: chunk.duration,
                        monotonicAnchor: observedAt,
                        data: chunk.data
                    ))
                }
            }()

            for await chunk in capturedChunks {
                try Task.checkCancellation()
                try await session.append(chunk)
            }
            try await captureTask
            try Task.checkCancellation()
            try await session.finish()
            try await collector.value
            return await detector.result
        } catch {
            collector.cancel()
            await session.cancel()
            throw error
        }
    }

    actor ReplayDetector {
        let generation: UInt64
        var detector: QuestionDetector
        var partials: [STTTranscriptEvent] = []
        var finals: [STTTranscriptEvent] = []
        var questions: [DetectedQuestion] = []
        var seenFinalSegments: Set<UInt64> = []

        init(generation: UInt64, configuration: QuestionDetector.Configuration) {
            self.generation = generation
            detector = QuestionDetector(configuration: configuration)
        }

        var result: STTReplayResult {
            STTReplayResult(partials: partials, finals: finals, detectedQuestions: questions)
        }

        func activity(
            _ range: Range<Duration>,
            isSpeechActive: Bool,
            observedAt: ContinuousClock.Instant,
            detectedAt: ContinuousClock.Instant? = nil
        ) {
            guard !range.isEmpty else { return }
            questions += detector.ingestAudioActivityBatch(
                range: range,
                isSpeechActive: isSpeechActive,
                observedAt: observedAt,
                detectedAt: detectedAt ?? ContinuousClock().now
            )
        }

        func transcript(_ event: STTTranscriptEvent, at: ContinuousClock.Instant? = nil) {
            guard event.generation == generation else { return }
            guard event.isFinal else {
                partials.append(event)
                return
            }
            guard seenFinalSegments.insert(event.segmentID).inserted else { return }
            finals.append(event)
            if let question = detector.ingestFinalOutcome(
                event.transcriptSegment,
                at: at ?? ContinuousClock().now
            ).detectedQuestion {
                questions.append(question)
            }
        }
    }
}
