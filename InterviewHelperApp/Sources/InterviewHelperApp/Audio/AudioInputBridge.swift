import AVFoundation
import CoreMedia
import Foundation
import NoteCore
import os
import ScreenCaptureKit
import Speech

enum AudioBridgeEvent: Sendable, Equatable {
    case activity(range: Range<Duration>, isSpeechActive: Bool, observedAt: ContinuousClock.Instant)
    case failure(AudioFailure)
}

struct AudioInputBridgeConfiguration: Sendable, Equatable {
    /// Maximum AnalyzerInput buffers queued before signaling `.discontinuity` overflow.
    let maxBufferedInputs: Int
    /// Maximum forward PTS gap tolerated before signaling `.discontinuity`.
    let maxForwardGapSeconds: Double
    /// Small backward PTS jitter tolerance before signaling `.discontinuity`.
    let maxBackwardToleranceSeconds: Double
    /// Linear PCM RMS threshold separating active speech signal from silence (~ -42 dBFS).
    let speechRMSThreshold: Float

    init(
        maxBufferedInputs: Int = 64,
        maxForwardGapSeconds: Double = 1.5,
        maxBackwardToleranceSeconds: Double = 0.05,
        speechRMSThreshold: Float = 0.008
    ) {
        self.maxBufferedInputs = max(1, maxBufferedInputs)
        self.maxForwardGapSeconds = max(0.05, maxForwardGapSeconds)
        self.maxBackwardToleranceSeconds = max(0.0, maxBackwardToleranceSeconds)
        self.speechRMSThreshold = max(0.0, speechRMSThreshold)
    }
}

/// Bridges ScreenCaptureKit audio callbacks on a dedicated serial queue into a bounded,
/// analyzer-format `AsyncStream<AnalyzerInput>` plus monotonic signal-activity events.
///
/// Concurrency invariant (`@unchecked Sendable`):
/// - `generation`, `targetFormat`, `configuration`, `processingQueue`, `analyzerInputs`, and
///   `events` are immutable after initialization.
/// - `converter`, `streamOriginPTS`, `expectedNextPTS`, and `emittedTargetFrames` are accessed
///   exclusively on `processingQueue`.
/// - `lifecycleLock` guards the `isClosed` flag and ensures both stream continuations are
///   finished at most once.
final class AudioInputBridge: @unchecked Sendable {
    private struct LifecycleState {
        var isClosed: Bool = false
        var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
        var eventContinuation: AsyncStream<AudioBridgeEvent>.Continuation?
    }

    let generation: UInt64
    let targetFormat: AVAudioFormat
    let configuration: AudioInputBridgeConfiguration
    let processingQueue: DispatchQueue
    let analyzerInputs: AsyncStream<AnalyzerInput>
    let events: AsyncStream<AudioBridgeEvent>

    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>

    // Accessed exclusively on `processingQueue`.
    private var converter: AVAudioConverter?
    private var streamOriginPTS: CMTime?
    private var expectedNextPTS: CMTime?
    private var emittedTargetFrames: Int64 = 0

    init(
        generation: UInt64,
        targetFormat: AVAudioFormat,
        configuration: AudioInputBridgeConfiguration = AudioInputBridgeConfiguration()
    ) {
        self.generation = generation
        self.targetFormat = targetFormat
        self.configuration = configuration
        self.processingQueue = DispatchQueue(
            label: "com.rizkydarm.InterviewNoteHelper.audio-bridge.\(generation)",
            qos: .userInitiated
        )

        let (inputStream, inputContinuation) = AsyncStream.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .bufferingOldest(configuration.maxBufferedInputs)
        )
        let (eventStream, eventContinuation) = AsyncStream.makeStream(
            of: AudioBridgeEvent.self,
            bufferingPolicy: .unbounded
        )

        self.analyzerInputs = inputStream
        self.events = eventStream
        self.lifecycleLock = OSAllocatedUnfairLock(
            initialState: LifecycleState(
                isClosed: false,
                inputContinuation: inputContinuation,
                eventContinuation: eventContinuation
            )
        )
    }

    /// Invoked synchronously on `processingQueue` from `SCStreamOutput`.
    /// Copies borrowed PCM data into owned `AVAudioPCMBuffer` storage before returning.
    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(processingQueue))

        guard !isClosed else {
            return
        }

        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer)
        else {
            return
        }

        let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard sampleCount > 0, sampleCount <= Int(Int32.max) else {
            return
        }

        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            failAndClose(.conversion)
            return
        }

        let sourceFormat = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        guard sourceFormat.sampleRate > 0, sourceFormat.channelCount > 0 else {
            failAndClose(.conversion)
            return
        }

        let frameCount = AVAudioFrameCount(sampleCount)
        guard let ownedBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            failAndClose(.conversion)
            return
        }
        ownedBuffer.frameLength = frameCount

        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(sampleCount),
            into: ownedBuffer.mutableAudioBufferList
        )
        guard copyStatus == noErr else {
            failAndClose(.conversion)
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let rawDuration = CMSampleBufferGetDuration(sampleBuffer)
        let resolvedDuration: CMTime
        if rawDuration.isValid, rawDuration.isNumeric, rawDuration.seconds > 0 {
            resolvedDuration = rawDuration
        } else {
            let timescale = CMTimeScale(max(1, Int32(sourceFormat.sampleRate.rounded())))
            resolvedDuration = CMTime(value: CMTimeValue(sampleCount), timescale: timescale)
        }

        processOwnedPCMBufferOnQueue(
            ownedBuffer,
            presentationTime: pts,
            duration: resolvedDuration,
            observedAt: ContinuousClock().now
        )
    }

    /// Testable entry point accepting an already-owned PCM buffer; dispatches synchronously
    /// onto `processingQueue` so queue-confined converter and timing checks run identically.
    func processPCMBuffer(
        _ pcmBuffer: AVAudioPCMBuffer,
        presentationTime: CMTime,
        duration: CMTime,
        observedAt: ContinuousClock.Instant = ContinuousClock().now
    ) {
        processingQueue.sync {
            processOwnedPCMBufferOnQueue(
                pcmBuffer,
                presentationTime: presentationTime,
                duration: duration,
                observedAt: observedAt
            )
        }
    }

    /// Idempotent teardown: marks closed, finishes both continuations once, and releases
    /// queue-confined converter and timing state.
    func close() {
        let continuations: (
            AsyncStream<AnalyzerInput>.Continuation?,
            AsyncStream<AudioBridgeEvent>.Continuation?
        ) = lifecycleLock.withLock { state in
            guard !state.isClosed else {
                return (nil, nil)
            }
            state.isClosed = true
            let inputs = state.inputContinuation
            let events = state.eventContinuation
            state.inputContinuation = nil
            state.eventContinuation = nil
            return (inputs, events)
        }

        continuations.0?.finish()
        continuations.1?.finish()

        processingQueue.async { [weak self] in
            self?.releaseQueueConfinedState()
        }
    }

    // MARK: - Queue-Confined Processing

    private var isClosed: Bool {
        lifecycleLock.withLock { $0.isClosed }
    }

    private func processOwnedPCMBufferOnQueue(
        _ ownedBuffer: AVAudioPCMBuffer,
        presentationTime: CMTime,
        duration: CMTime,
        observedAt: ContinuousClock.Instant
    ) {
        dispatchPrecondition(condition: .onQueue(processingQueue))

        guard !isClosed else {
            return
        }

        guard ownedBuffer.frameLength > 0,
              ownedBuffer.format.sampleRate > 0,
              ownedBuffer.format.channelCount > 0
        else {
            return
        }

        guard presentationTime.isValid, presentationTime.isNumeric else {
            failAndClose(.discontinuity)
            return
        }

        let effectiveDuration: CMTime
        if duration.isValid, duration.isNumeric, duration.seconds > 0 {
            effectiveDuration = duration
        } else {
            let timescale = CMTimeScale(max(1, Int32(ownedBuffer.format.sampleRate.rounded())))
            effectiveDuration = CMTime(value: CMTimeValue(ownedBuffer.frameLength), timescale: timescale)
        }

        if let origin = streamOriginPTS {
            let relativeStart = CMTimeSubtract(presentationTime, origin)
            if relativeStart.seconds < -configuration.maxBackwardToleranceSeconds {
                failAndClose(.discontinuity)
                return
            }
        } else {
            streamOriginPTS = presentationTime
        }

        if let expected = expectedNextPTS {
            let delta = CMTimeSubtract(presentationTime, expected).seconds
            if delta < -configuration.maxBackwardToleranceSeconds
                || delta > configuration.maxForwardGapSeconds
            {
                failAndClose(.discontinuity)
                return
            }
        }
        expectedNextPTS = CMTimeAdd(presentationTime, effectiveDuration)

        let rms = Self.computeRMS(of: ownedBuffer)
        let isSpeechActive = rms >= configuration.speechRMSThreshold

        let outputBuffer: AVAudioPCMBuffer
        if ownedBuffer.format == targetFormat {
            outputBuffer = ownedBuffer
        } else {
            guard let converted = convertToTargetFormat(ownedBuffer) else {
                failAndClose(.conversion)
                return
            }
            outputBuffer = converted
        }

        guard outputBuffer.frameLength > 0 else {
            return
        }

        let targetSampleRate = targetFormat.sampleRate
        guard targetSampleRate > 0 else {
            failAndClose(.conversion)
            return
        }

        let startFrames = emittedTargetFrames
        let endFrames = startFrames + Int64(outputBuffer.frameLength)
        emittedTargetFrames = endFrames

        let timescale = CMTimeScale(max(1, Int32(targetSampleRate.rounded())))
        let bufferStartTime = CMTime(value: startFrames, timescale: timescale)
        let analyzerInput = AnalyzerInput(buffer: outputBuffer, bufferStartTime: bufferStartTime)

        let startSeconds = Double(startFrames) / targetSampleRate
        let endSeconds = Double(endFrames) / targetSampleRate
        let activityRange = Duration.seconds(startSeconds)..<Duration.seconds(endSeconds)

        let yieldResult = yieldAnalyzerInput(analyzerInput)
        switch yieldResult {
        case .enqueued:
            yieldEvent(.activity(range: activityRange, isSpeechActive: isSpeechActive, observedAt: observedAt))
        case .dropped:
            // Bounded pipeline overflow: never silently drop audio; trigger discontinuity reset.
            failAndClose(.discontinuity)
        case .terminated:
            close()
        }
    }

    private func convertToTargetFormat(_ sourceBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        dispatchPrecondition(condition: .onQueue(processingQueue))

        let activeConverter: AVAudioConverter
        if let existing = converter, existing.inputFormat == sourceBuffer.format {
            activeConverter = existing
        } else {
            guard let created = AVAudioConverter(from: sourceBuffer.format, to: targetFormat) else {
                return nil
            }
            converter = created
            activeConverter = created
        }

        let sampleRateRatio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
        let estimatedFrames = ceil(Double(sourceBuffer.frameLength) * sampleRateRatio)
        let outputCapacity = max(AVAudioFrameCount(1), AVAudioFrameCount(estimatedFrames) + 64)

        // Fresh buffer allocated per transfer; never recycled while consumed by SpeechAnalyzer.
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputCapacity
        ) else {
            return nil
        }

        var didSupplyInput = false
        var conversionError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        guard status != .error, conversionError == nil else {
            return nil
        }

        return outputBuffer
    }

    private func yieldAnalyzerInput(
        _ input: AnalyzerInput
    ) -> AsyncStream<AnalyzerInput>.Continuation.YieldResult {
        let continuation: AsyncStream<AnalyzerInput>.Continuation? = lifecycleLock.withLock { state in
            guard !state.isClosed else { return nil }
            return state.inputContinuation
        }
        guard let continuation else {
            return .terminated
        }
        return continuation.yield(input)
    }

    private func yieldEvent(_ event: AudioBridgeEvent) {
        let continuation: AsyncStream<AudioBridgeEvent>.Continuation? = lifecycleLock.withLock { state in
            guard !state.isClosed else { return nil }
            return state.eventContinuation
        }
        continuation?.yield(event)
    }

    private func failAndClose(_ failure: AudioFailure) {
        let continuations: (
            AsyncStream<AnalyzerInput>.Continuation?,
            AsyncStream<AudioBridgeEvent>.Continuation?
        ) = lifecycleLock.withLock { state in
            guard !state.isClosed else {
                return (nil, nil)
            }
            state.isClosed = true
            let inputs = state.inputContinuation
            let events = state.eventContinuation
            state.inputContinuation = nil
            state.eventContinuation = nil
            return (inputs, events)
        }

        continuations.0?.finish()
        continuations.1?.yield(.failure(failure))
        continuations.1?.finish()
        releaseQueueConfinedState()
    }

    private func releaseQueueConfinedState() {
        dispatchPrecondition(condition: .onQueue(processingQueue))
        converter?.reset()
        converter = nil
        streamOriginPTS = nil
        expectedNextPTS = nil
        emittedTargetFrames = 0
    }

    static func computeRMS(of buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else {
            return 0.0
        }

        let isInterleaved = buffer.format.isInterleaved
        let channelCount = max(1, Int(buffer.format.channelCount))
        let expectedSamplesPerBuffer = isInterleaved ? (frameLength * channelCount) : frameLength
        let bufferList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)

        var sumSquares: Double = 0.0
        var totalSamples: Int = 0

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            for audioBuffer in bufferList {
                guard let mData = audioBuffer.mData, audioBuffer.mDataByteSize > 0 else {
                    continue
                }
                let available = Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size
                let count = min(expectedSamplesPerBuffer, available)
                guard count > 0 else { continue }
                let ptr = mData.assumingMemoryBound(to: Float.self)
                for index in 0..<count {
                    let sample = Double(ptr[index])
                    if sample.isFinite {
                        sumSquares += sample * sample
                        totalSamples += 1
                    }
                }
            }

        case .pcmFormatInt16:
            let scale = 1.0 / 32768.0
            for audioBuffer in bufferList {
                guard let mData = audioBuffer.mData, audioBuffer.mDataByteSize > 0 else {
                    continue
                }
                let available = Int(audioBuffer.mDataByteSize) / MemoryLayout<Int16>.size
                let count = min(expectedSamplesPerBuffer, available)
                guard count > 0 else { continue }
                let ptr = mData.assumingMemoryBound(to: Int16.self)
                for index in 0..<count {
                    let sample = Double(ptr[index]) * scale
                    sumSquares += sample * sample
                    totalSamples += 1
                }
            }

        case .pcmFormatInt32:
            let scale = 1.0 / 2_147_483_648.0
            for audioBuffer in bufferList {
                guard let mData = audioBuffer.mData, audioBuffer.mDataByteSize > 0 else {
                    continue
                }
                let available = Int(audioBuffer.mDataByteSize) / MemoryLayout<Int32>.size
                let count = min(expectedSamplesPerBuffer, available)
                guard count > 0 else { continue }
                let ptr = mData.assumingMemoryBound(to: Int32.self)
                for index in 0..<count {
                    let sample = Double(ptr[index]) * scale
                    sumSquares += sample * sample
                    totalSamples += 1
                }
            }

        default:
            return 0.0
        }

        guard totalSamples > 0 else {
            return 0.0
        }
        return Float((sumSquares / Double(totalSamples)).squareRoot())
    }
}

/// Generation-scoped ScreenCaptureKit output/delegate proxy that accepts ONLY `.audio` samples
/// and never registers or handles screen frames or microphone output.
///
/// Concurrency invariant (`@unchecked Sendable`):
/// - All stored properties are immutable `let` references to `Sendable` values (`UInt64`,
///   `AudioInputBridge`, `@Sendable` closure).
final class ScreenCaptureAudioOutputProxy: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let generation: UInt64
    private let bridge: AudioInputBridge
    private let onStreamStopped: @Sendable (UInt64, AudioFailure) -> Void

    init(
        generation: UInt64,
        bridge: AudioInputBridge,
        onStreamStopped: @escaping @Sendable (UInt64, AudioFailure) -> Void
    ) {
        self.generation = generation
        self.bridge = bridge
        self.onStreamStopped = onStreamStopped
        super.init()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio else {
            return
        }
        bridge.processSampleBuffer(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let failure = Self.classifyStreamError(error)
        onStreamStopped(generation, failure)
    }

    static func classifyStreamError(_ error: any Error) -> AudioFailure {
        if let scError = error as? SCStreamError, scError.code == .userDeclined {
            return .denied(.systemAudio)
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.Code.userDeclined.rawValue
        {
            return .denied(.systemAudio)
        }
        return .capture
    }
}
