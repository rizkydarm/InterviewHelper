import AVFoundation
import CoreMedia
import Foundation
import NoteCore
import os
import ScreenCaptureKit

enum AudioBridgeEvent: Sendable, Equatable {
    case activity(range: Range<Duration>, isSpeechActive: Bool, observedAt: ContinuousClock.Instant)
    case failure(AudioFailure)
}

struct AudioInputBridgeConfiguration: Sendable, Equatable {
    /// Maximum PCM chunks queued before signaling `.discontinuity` overflow.
    let maxBufferedInputs: Int
    /// Small backward PTS jitter tolerance before signaling `.discontinuity`.
    let maxBackwardToleranceSeconds: Double
    /// Linear PCM RMS threshold separating active speech signal from silence (~ -42 dBFS).
    let speechRMSThreshold: Float

    init(
        maxBufferedInputs: Int = 64,
        maxBackwardToleranceSeconds: Double = 0.05,
        speechRMSThreshold: Float = 0.008
    ) {
        self.maxBufferedInputs = max(1, maxBufferedInputs)
        self.maxBackwardToleranceSeconds = max(0.0, maxBackwardToleranceSeconds)
        self.speechRMSThreshold = max(0.0, speechRMSThreshold)
    }
}

// MARK: - AVAudioFormat / AVAudioPCMBuffer <-> STTPCMFormat / STTPCMChunk Conversion

extension AVAudioFormat {
    convenience init?(sttPCMFormat: STTPCMFormat) {
        guard sttPCMFormat.isValid,
              sttPCMFormat.channelCount <= Int(UInt32.max)
        else {
            return nil
        }

        let commonFormat: AVAudioCommonFormat
        switch sttPCMFormat.sampleFormat {
        case .float32:
            commonFormat = .pcmFormatFloat32
        case .int16:
            commonFormat = .pcmFormatInt16
        case .int32:
            commonFormat = .pcmFormatInt32
        }

        self.init(
            commonFormat: commonFormat,
            sampleRate: sttPCMFormat.sampleRate,
            channels: AVAudioChannelCount(sttPCMFormat.channelCount),
            interleaved: sttPCMFormat.isInterleaved
        )
    }

    var sttPCMFormat: STTPCMFormat? {
        guard sampleRate.isFinite, sampleRate > 0, channelCount > 0 else {
            return nil
        }

        let sampleFormat: STTSampleFormat
        switch commonFormat {
        case .pcmFormatFloat32:
            sampleFormat = .float32
        case .pcmFormatInt16:
            sampleFormat = .int16
        case .pcmFormatInt32:
            sampleFormat = .int32
        default:
            return nil
        }

        return STTPCMFormat(
            sampleRate: sampleRate,
            channelCount: Int(channelCount),
            sampleFormat: sampleFormat,
            isInterleaved: isInterleaved
        )
    }
}

extension AVAudioPCMBuffer {
    /// Copies PCM sample bytes into an owned, `Sendable` `STTPCMChunk`.
    func makeOwnedSTTPCMChunk(
        generation: UInt64,
        format targetFormat: STTPCMFormat,
        streamTime: Duration,
        duration: Duration,
        monotonicAnchor: ContinuousClock.Instant
    ) -> STTPCMChunk? {
        let frames = Int(frameLength)
        guard frames >= 0,
              targetFormat.isValid,
              format.sttPCMFormat == targetFormat
        else {
            return nil
        }

        let expectedTotalBytes = frames * targetFormat.bytesPerFrame
        guard frames > 0 else {
            return STTPCMChunk(
                generation: generation,
                format: targetFormat,
                frameCount: 0,
                streamTime: streamTime,
                duration: duration,
                monotonicAnchor: monotonicAnchor,
                data: Data()
            )
        }

        let bufferList = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        var ownedBytes = Data()
        ownedBytes.reserveCapacity(expectedTotalBytes)

        if targetFormat.isInterleaved || targetFormat.channelCount == 1 {
            guard let first = bufferList.first,
                  let baseAddress = first.mData,
                  Int(first.mDataByteSize) >= expectedTotalBytes
            else {
                return nil
            }
            ownedBytes.append(
                baseAddress.assumingMemoryBound(to: UInt8.self),
                count: expectedTotalBytes
            )
        } else {
            let expectedBytesPerChannel = frames * targetFormat.bytesPerSample
            guard bufferList.count >= targetFormat.channelCount else {
                return nil
            }
            for channelIndex in 0..<targetFormat.channelCount {
                let audioBuffer = bufferList[channelIndex]
                guard let baseAddress = audioBuffer.mData,
                      Int(audioBuffer.mDataByteSize) >= expectedBytesPerChannel
                else {
                    return nil
                }
                ownedBytes.append(
                    baseAddress.assumingMemoryBound(to: UInt8.self),
                    count: expectedBytesPerChannel
                )
            }
        }

        guard ownedBytes.count == expectedTotalBytes else {
            return nil
        }

        return STTPCMChunk(
            generation: generation,
            format: targetFormat,
            frameCount: frames,
            streamTime: streamTime,
            duration: duration,
            monotonicAnchor: monotonicAnchor,
            data: ownedBytes
        )
    }
}

extension STTPCMChunk {
    /// Materializes a fresh, owned `AVAudioPCMBuffer` matching `avFormat` for Apple SpeechAnalyzer.
    func makeAVAudioPCMBuffer(format avFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard hasValidByteCount,
              avFormat.sttPCMFormat == format,
              frameCount <= Int(AVAudioFrameCount.max)
        else {
            return nil
        }

        let frameLength = AVAudioFrameCount(frameCount)
        let capacity = max(AVAudioFrameCount(1), frameLength)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: avFormat, frameCapacity: capacity) else {
            return nil
        }
        buffer.frameLength = frameLength
        guard frameCount > 0 else {
            return buffer
        }

        let bufferList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let expectedTotalBytes = expectedByteCount

        let copied: Bool = data.withUnsafeBytes { rawSource in
            guard let sourceBase = rawSource.baseAddress else {
                return false
            }

            if format.isInterleaved || format.channelCount == 1 {
                guard let first = bufferList.first,
                      let destination = first.mData,
                      Int(first.mDataByteSize) >= expectedTotalBytes
                else {
                    return false
                }
                memcpy(destination, sourceBase, expectedTotalBytes)
                return true
            } else {
                let bytesPerChannel = frameCount * format.bytesPerSample
                guard bufferList.count >= format.channelCount else {
                    return false
                }
                for channelIndex in 0..<format.channelCount {
                    let audioBuffer = bufferList[channelIndex]
                    guard let destination = audioBuffer.mData,
                          Int(audioBuffer.mDataByteSize) >= bytesPerChannel
                    else {
                        return false
                    }
                    let sourceOffset = sourceBase.advanced(by: channelIndex * bytesPerChannel)
                    memcpy(destination, sourceOffset, bytesPerChannel)
                }
                return true
            }
        }

        return copied ? buffer : nil
    }
}

// MARK: - AudioInputBridge

/// Bridges system audio callbacks on a dedicated serial queue into a bounded,
/// provider-format `AsyncStream<STTPCMChunk>` plus monotonic signal-activity events.
///
/// Concurrency invariant (`@unchecked Sendable`):
/// - `generation`, `targetPCMFormat`, `targetFormat`, `configuration`, `processingQueue`,
///   `pcmChunks`, and `events` are immutable after initialization.
/// - `converter`, `streamOriginPTS`, `expectedNextPTS`, and `emittedTargetFrames` are accessed
///   exclusively on `processingQueue`.
/// - `lifecycleLock` guards `isClosed` and ensures both stream continuations finish at most once.
final class AudioInputBridge: @unchecked Sendable {
    private struct LifecycleState {
        var failure: AudioFailure?
        var lastInput: ContinuousClock.Instant?
        var isClosed: Bool = false
        var chunkContinuation: AsyncStream<STTPCMChunk>.Continuation?
        var eventContinuation: AsyncStream<AudioBridgeEvent>.Continuation?
    }

    let generation: UInt64
    let targetPCMFormat: STTPCMFormat
    let targetFormat: AVAudioFormat?
    let configuration: AudioInputBridgeConfiguration
    let processingQueue: DispatchQueue
    let pcmChunks: AsyncStream<STTPCMChunk>
    let events: AsyncStream<AudioBridgeEvent>

    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>

    // Accessed exclusively on `processingQueue`.
    private var converter: AVAudioConverter?
    private var streamOriginPTS: CMTime?
    private var expectedNextPTS: CMTime?
    private var emittedTargetFrames: Int64 = 0

    init(
        generation: UInt64,
        targetFormat targetPCMFormat: STTPCMFormat,
        configuration: AudioInputBridgeConfiguration = AudioInputBridgeConfiguration()
    ) {
        self.generation = generation
        self.targetPCMFormat = targetPCMFormat
        self.targetFormat = AVAudioFormat(sttPCMFormat: targetPCMFormat)
        self.configuration = configuration
        self.processingQueue = DispatchQueue(
            label: "com.rizkydarm.InterviewNoteHelper.audio-bridge.\(generation)",
            qos: .userInitiated
        )

        let (chunkStream, chunkContinuation) = AsyncStream.makeStream(
            of: STTPCMChunk.self,
            bufferingPolicy: .bufferingOldest(configuration.maxBufferedInputs)
        )
        let (eventStream, eventContinuation) = AsyncStream.makeStream(
            of: AudioBridgeEvent.self,
            bufferingPolicy: .bufferingNewest(configuration.maxBufferedInputs)
        )

        self.pcmChunks = chunkStream
        self.events = eventStream
        self.lifecycleLock = OSAllocatedUnfairLock(
            initialState: LifecycleState(
                isClosed: false,
                chunkContinuation: chunkContinuation,
                eventContinuation: eventContinuation
            )
        )
    }

    convenience init(
        generation: UInt64,
        targetFormat avFormat: AVAudioFormat,
        configuration: AudioInputBridgeConfiguration = AudioInputBridgeConfiguration()
    ) {
        let pcmFormat = avFormat.sttPCMFormat ?? STTPCMFormat(
            sampleRate: avFormat.sampleRate,
            channelCount: Int(avFormat.channelCount),
            sampleFormat: .float32,
            isInterleaved: avFormat.isInterleaved
        )
        self.init(
            generation: generation,
            targetFormat: pcmFormat,
            configuration: configuration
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

    func processTapBuffer(_ buffer: AVAudioPCMBuffer, sample: Int64, observedAt: ContinuousClock.Instant) {
        dispatchPrecondition(condition: .onQueue(processingQueue))
        let rate = CMTimeScale(buffer.format.sampleRate.rounded())
        processOwnedPCMBufferOnQueue(
            buffer,
            presentationTime: CMTime(value: sample, timescale: rate),
            duration: CMTime(value: Int64(buffer.frameLength), timescale: rate),
            observedAt: observedAt
        )
    }

    func failCaptureOnProcessingQueue(_ failure: AudioFailure) {
        dispatchPrecondition(condition: .onQueue(processingQueue))
        failAndClose(failure)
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
            AsyncStream<STTPCMChunk>.Continuation?,
            AsyncStream<AudioBridgeEvent>.Continuation?
        ) = lifecycleLock.withLock { state in
            guard !state.isClosed else {
                return (nil, nil)
            }
            state.isClosed = true
            let chunks = state.chunkContinuation
            let events = state.eventContinuation
            state.chunkContinuation = nil
            state.eventContinuation = nil
            return (chunks, events)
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

        guard let targetFormat else {
            failAndClose(.conversion)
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
                || delta > 1 / ownedBuffer.format.sampleRate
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
            guard let converted = convertToTargetFormat(ownedBuffer, targetFormat: targetFormat) else {
                failAndClose(.conversion)
                return
            }
            outputBuffer = converted
        }

        lifecycleLock.withLock { $0.lastInput = ContinuousClock.now }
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

        let startMicros = Int64(((Double(startFrames) / targetSampleRate) * 1_000_000.0).rounded())
        let endMicros = Int64(((Double(endFrames) / targetSampleRate) * 1_000_000.0).rounded())
        let streamTime = Duration.microseconds(max(0, startMicros))
        let chunkDuration = Duration.microseconds(max(0, endMicros - startMicros))

        guard let chunk = outputBuffer.makeOwnedSTTPCMChunk(
            generation: generation,
            format: targetPCMFormat,
            streamTime: streamTime,
            duration: chunkDuration,
            monotonicAnchor: observedAt
        ) else {
            failAndClose(.conversion)
            return
        }

        let yieldResult = yieldChunk(chunk)
        switch yieldResult {
        case .enqueued:
            yieldEvent(.activity(range: chunk.streamRange, isSpeechActive: isSpeechActive, observedAt: observedAt))
        case .dropped:
            // Bounded pipeline overflow: never silently drop audio; trigger discontinuity reset.
            failAndClose(.discontinuity)
        case .terminated:
            close()
        }
    }

    private func convertToTargetFormat(
        _ sourceBuffer: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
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

        // Fresh buffer allocated per transfer; never recycled across downstream consumers.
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

    private func yieldChunk(
        _ chunk: STTPCMChunk
    ) -> AsyncStream<STTPCMChunk>.Continuation.YieldResult {
        let continuation: AsyncStream<STTPCMChunk>.Continuation? = lifecycleLock.withLock { state in
            guard !state.isClosed else { return nil }
            return state.chunkContinuation
        }
        guard let continuation else {
            return .terminated
        }
        return continuation.yield(chunk)
    }

    private func yieldEvent(_ event: AudioBridgeEvent) {
        let continuation: AsyncStream<AudioBridgeEvent>.Continuation? = lifecycleLock.withLock { state in
            guard !state.isClosed else { return nil }
            return state.eventContinuation
        }
        if let continuation, case .dropped = continuation.yield(event) {
            failAndClose(.discontinuity)
        }
    }

    func drainProcessingQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            processingQueue.async { continuation.resume() }
        }
    }

    func waitForInput(timeout: Duration = .seconds(3)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        repeat {
            try Task.checkCancellation()
            let (failure, lastInput) = lifecycleLock.withLock { ($0.failure, $0.lastInput) }
            if let failure { throw failure }
            if lastInput != nil { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw terminalFailure ?? .capture
    }

    func checkInputLiveness(since startedAt: ContinuousClock.Instant, timeout: Duration = .seconds(3)) {
        dispatchPrecondition(condition: .onQueue(processingQueue))
        let lastInput = lifecycleLock.withLock { $0.lastInput ?? startedAt }
        if lastInput.duration(to: .now) >= timeout {
            failAndClose(.capture)
        }
    }

    var terminalFailure: AudioFailure? { lifecycleLock.withLock { $0.failure } }

    private func failAndClose(_ failure: AudioFailure) {
        let continuations: (
            AsyncStream<STTPCMChunk>.Continuation?,
            AsyncStream<AudioBridgeEvent>.Continuation?
        ) = lifecycleLock.withLock { state in
            guard !state.isClosed else {
                return (nil, nil)
            }
            state.isClosed = true
            state.failure = failure
            let chunks = state.chunkContinuation
            let events = state.eventContinuation
            state.chunkContinuation = nil
            state.eventContinuation = nil
            return (chunks, events)
        }

        continuations.1?.yield(.failure(failure))
        continuations.0?.finish()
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
            return .denied(.screenCaptureFallback)
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.Code.userDeclined.rawValue
        {
            return .denied(.screenCaptureFallback)
        }
        return .capture
    }
}
