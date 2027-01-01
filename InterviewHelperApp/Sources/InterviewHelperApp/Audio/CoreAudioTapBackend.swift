import AVFoundation
import CoreAudio
import CTapInput
import Darwin
import Foundation
import NoteCore
import os
import Synchronization

// The control owner invokes these functions serially. Tests can replace one HAL
// operation at a time without involving the real permission service.
struct CoreAudioTapHAL: @unchecked Sendable {
    var readProperty = AudioObjectGetPropertyData
    var propertySize = AudioObjectGetPropertyDataSize
    var createTap = AudioHardwareCreateProcessTap
    var destroyTap = AudioHardwareDestroyProcessTap
    var createAggregate = AudioHardwareCreateAggregateDevice
    var destroyAggregate = AudioHardwareDestroyAggregateDevice
    var createIOProc = TapInputRegister
    var destroyIOProc = AudioDeviceDestroyIOProcID
    var startIO = AudioDeviceStart
    var stopIO = AudioDeviceStop
    var addListener = AudioObjectAddPropertyListenerBlock
    var removeListener = AudioObjectRemovePropertyListenerBlock

    static func recordingStartFailure(_ status: OSStatus) -> AudioFailure? {
        switch status {
        case noErr: return nil
        case kAudioDevicePermissionsError: return .denied(.systemAudio)
        default: return .capture
        }
    }
}

actor LiveCoreAudioTapBackend: SystemAudioCaptureBackend {
    private var previousSession: CoreAudioTapSession?
    private let hal: CoreAudioTapHAL

    init(hal: CoreAudioTapHAL = CoreAudioTapHAL()) {
        self.hal = hal
    }

    func canStartNewCapture() async -> Bool { previousSession?.isDisposed != false }

    func checkSystemAudioPermission() async -> AudioPermissionCheckResult { .checkedAtStart }

    func requestSystemAudioPermission() async -> Bool { false }

    func startCapture(
        generation: UInt64,
        targetFormat: STTPCMFormat
    ) async throws -> any SystemAudioCaptureSession {
        try Task.checkCancellation()
        guard #available(macOS 14.2, *) else { throw CaptureStartupError.unsupportedTapAPI }
        guard previousSession?.isDisposed != false else { throw AudioFailure.capture }

        let session = CoreAudioTapSession(generation: generation, targetFormat: targetFormat, hal: hal)
        previousSession = session
        do {
            try await withTaskCancellationHandler {
                try await session.start()
            } onCancel: {
                session.retireInput()
            }
            return session
        } catch {
            session.retireInput()
            let cleanup = Task { await session.stop() }
            if Task.isCancelled {
                await cleanup.value
                throw CancellationError()
            }
            throw NativeCaptureStartFailure(failure: error as? AudioFailure ?? .capture, cleanup: cleanup)
        }
    }
}

// A single HAL producer and serial worker share eight slots. At 512 frames and
// 48 kHz the ring holds 85 ms. The callback is implemented in C.
final class TapInputRing: @unchecked Sendable {
    static let capacity = 8
    let context: OpaquePointer
    private let planeCount: Int
    private let channelsPerPlane: UInt32
    private let bytesPerFrame: Int

    init?(maximumFrames: Int, planeCount: Int, channelsPerPlane: UInt32, bytesPerFrame: Int) {
        guard let context = TapInputCreate(maximumFrames, planeCount, channelsPerPlane, bytesPerFrame) else {
            return nil
        }
        self.context = context
        self.planeCount = planeCount
        self.channelsPerPlane = channelsPerPlane
        self.bytesPerFrame = bytesPerFrame
    }

    deinit { TapInputDestroy(context) }

    func arm() { TapInputArm(context) }
    func disarm() { TapInputDisarm(context) }

    var failure: AudioFailure? {
        switch TapInputGetFault(context) {
        case TapInputOverflow: return .discontinuity
        case TapInputInvalidBuffer: return .conversion
        default: return nil
        }
    }

    func read(format: AVAudioFormat) throws -> (AVAudioPCMBuffer, AudioTimeStamp)? {
        var time = AudioTimeStamp()
        let size = TapInputPeek(context, &time)
        guard size > 0 else { return nil }
        let frames = AVAudioFrameCount(size / bytesPerFrame)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw AudioFailure.conversion
        }
        buffer.frameLength = frames
        let output = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard output.count == planeCount else { throw AudioFailure.conversion }
        for plane in 0..<planeCount {
            guard let destination = output[plane].mData,
                  let source = TapInputReadPlane(context, plane),
                  Int(output[plane].mDataByteSize) == size,
                  output[plane].mNumberChannels == channelsPerPlane else {
                throw AudioFailure.conversion
            }
            destination.copyMemory(from: source, byteCount: size)
        }
        TapInputRelease(context)
        return (buffer, time)
    }
}

private final class CoreAudioTapSession: SystemAudioCaptureSession, @unchecked Sendable {
    let pcmChunks: AsyncStream<STTPCMChunk>
    let events: AsyncStream<AudioBridgeEvent>
    var terminalFailure: AudioFailure? { bridge.terminalFailure }
    var isDisposed: Bool { disposed.load(ordering: .acquiring) }

    private let bridge: AudioInputBridge
    private let hal: CoreAudioTapHAL
    private let controlQueue = DispatchQueue(label: "com.rizkydarm.InterviewNoteHelper.tap-control")
    private let disposed = Atomic<Bool>(false)
    private let retired = Atomic<Bool>(false)
    private let started = Atomic<Bool>(false)
    private let input = OSAllocatedUnfairLock<TapInputRing?>(initialState: nil)
    private let logger = Logger(subsystem: "com.rizkydarm.InterviewNoteHelper", category: "CoreAudioTap")

    // Control-queue confined. A failed release retains the corresponding handle.
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var ioRing: Unmanaged<TapInputRing>?
    private var ioStarted = false
    private var ownedInputStream = AudioObjectID(kAudioObjectUnknown)
    private var didClose = false
    private var timer: DispatchSourceTimer?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(generation: UInt64, targetFormat: STTPCMFormat, hal: CoreAudioTapHAL) {
        let bridge = AudioInputBridge(generation: generation, targetFormat: targetFormat)
        self.bridge = bridge
        self.hal = hal
        pcmChunks = bridge.pcmChunks
        events = bridge.events
    }

    func retireInput() {
        retired.store(true, ordering: .releasing)
        input.withLock { $0?.disarm() }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            controlQueue.async {
                do {
                    try self.open()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        try await bridge.waitForInput()
    }

    func stop() async {
        retireInput()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            controlQueue.async {
                self.close()
                continuation.resume()
            }
        }
    }

    private func open() throws {
        try checkRetired()
        let system = AudioObjectID(kAudioObjectSystemObject)
        var pid = ProcessInfo.processInfo.processIdentifier
        var process = AudioObjectID(kAudioObjectUnknown)
        var processAddress = Self.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(hal.readProperty(
            system, &processAddress, UInt32(MemoryLayout.size(ofValue: pid)), &pid, &size, &process
        ), operation: "translate PID")
        guard size == MemoryLayout<AudioObjectID>.size, process != kAudioObjectUnknown else {
            throw AudioFailure.capture
        }

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        description.name = "InterviewNoteHelper System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(hal.createTap(description, &tap), operation: "create tap")
        guard tap != kAudioObjectUnknown else { throw AudioFailure.capture }
        try checkRetired()

        var uidAddress = Self.address(kAudioTapPropertyUID)
        var retainedUID: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: retainedUID))
        try check(hal.readProperty(tap, &uidAddress, 0, nil, &size, &retainedUID), operation: "tap UID")
        guard let retainedUID else { throw AudioFailure.capture }
        let uid = retainedUID.takeRetainedValue() as String
        guard !uid.isEmpty, size == MemoryLayout.size(ofValue: retainedUID) else { throw AudioFailure.capture }

        let aggregateUID = UUID().uuidString
        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "InterviewNoteHelper System Audio \(aggregateUID)",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            // Explicit AudioDeviceStart below drives I/O even before an app begins playback.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid]],
        ]
        try check(hal.createAggregate(properties as CFDictionary, &aggregate), operation: "create aggregate")
        guard aggregate != kAudioObjectUnknown else { throw AudioFailure.capture }
        try checkRetired()

        var tapFormat = AudioStreamBasicDescription()
        try readProperty(tap, Self.address(kAudioTapPropertyFormat), into: &tapFormat)
        let inputScope = kAudioDevicePropertyScopeInput
        var inputStream = AudioObjectID(kAudioObjectUnknown)
        var streamsAddress = Self.address(kAudioDevicePropertyStreams, scope: inputScope)
        let idSize = UInt32(MemoryLayout<AudioObjectID>.size)
        size = 0
        try check(hal.propertySize(aggregate, &streamsAddress, 0, nil, &size), operation: "input streams size")
        guard size == idSize else { throw AudioFailure.capture }
        try readProperty(aggregate, streamsAddress, into: &inputStream)
        guard inputStream != kAudioObjectUnknown else { throw AudioFailure.capture }
        ownedInputStream = inputStream

        var inputFormat = AudioStreamBasicDescription()
        let inputFormatAddress = Self.address(kAudioStreamPropertyVirtualFormat)
        try readProperty(inputStream, inputFormatAddress, into: &inputFormat)
        try validateInputChannels(inputFormat.mChannelsPerFrame)
        var nominalRate: Float64 = 0
        try readProperty(aggregate, Self.address(kAudioDevicePropertyNominalSampleRate), into: &nominalRate)
        guard inputFormat.mFormatID == kAudioFormatLinearPCM,
              tapFormat.mFormatID == kAudioFormatLinearPCM,
              inputFormat.mSampleRate == nominalRate,
              inputFormat.mSampleRate.isFinite, inputFormat.mSampleRate >= 1,
              inputFormat.mSampleRate <= Double(Int32.max),
              (1...2).contains(inputFormat.mChannelsPerFrame),
              (1...16).contains(inputFormat.mBytesPerFrame),
              inputFormat.mFramesPerPacket == 1,
              inputFormat.mBytesPerFrame == inputFormat.mBytesPerPacket,
              let format = AVAudioFormat(streamDescription: &inputFormat),
              format.sttPCMFormat != nil else { throw AudioFailure.conversion }

        var frameRange = AudioValueRange()
        let frameRangeAddress = Self.address(kAudioDevicePropertyBufferFrameSizeRange)
        try readProperty(aggregate, frameRangeAddress, into: &frameRange)
        guard let maximumFrames = Int(exactly: frameRange.mMaximum), (1...16_384).contains(maximumFrames) else {
            throw AudioFailure.capture
        }
        guard let ring = TapInputRing(
            maximumFrames: maximumFrames,
            planeCount: format.isInterleaved ? 1 : Int(format.channelCount),
            channelsPerPlane: format.isInterleaved ? format.channelCount : 1,
            bytesPerFrame: Int(inputFormat.mBytesPerFrame)
        ) else { throw AudioFailure.capture }

        try listen(tap, Self.address(kAudioTapPropertyFormat), failure: .conversion)
        try listen(inputStream, inputFormatAddress, failure: .conversion)
        try listen(aggregate, streamsAddress, failure: .capture)
        try listen(aggregate, Self.address(kAudioDevicePropertyNominalSampleRate), failure: .conversion)
        try listen(aggregate, Self.address(kAudioDevicePropertyDeviceIsAlive), failure: .capture)
        try listen(system, Self.address(kAudioHardwarePropertyDefaultOutputDevice), failure: .capture)
        try listen(system, Self.address(kAudioHardwarePropertyServiceRestarted), failure: .capture)
        input.withLock { stored in
            stored = ring
            if !retired.load(ordering: .acquiring) { ring.arm() }
        }
        installWorker(ring: ring, format: format)
        try checkRetired()

        ioRing = Unmanaged.passRetained(ring)
        try check(hal.createIOProc(aggregate, ring.context, &ioProc), operation: "register IOProc")
        guard let ioProc else { throw AudioFailure.capture }
        try checkRetired()
        let status = hal.startIO(aggregate, ioProc)
        if let failure = CoreAudioTapHAL.recordingStartFailure(status) {
            _ = cleaned(status, operation: "start IO")
            throw failure
        }
        ioStarted = true
        started.store(true, ordering: .releasing)
    }

    private func installWorker(ring: TapInputRing, format: AVAudioFormat) {
        let worker = DispatchSource.makeTimerSource(queue: bridge.processingQueue)
        let workerState = WorkerState(format)
        let clock = ContinuousClock()
        let hostReference = mach_absolute_time()
        let clockReference = clock.now

        worker.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .milliseconds(1))
        worker.setEventHandler { [weak self] in
            guard let self, !self.retired.load(ordering: .acquiring) else { return }
            do {
                if let failure = ring.failure { throw failure }
                for _ in 0..<TapInputRing.capacity {
                    guard let (buffer, time) = try ring.read(format: workerState.format) else { break }
                    guard time.mFlags.contains(.sampleTimeValid), time.mFlags.contains(.hostTimeValid),
                          time.mHostTime != 0, let sample = Int64(exactly: time.mSampleTime.rounded()) else {
                        throw AudioFailure.discontinuity
                    }

                    let offset = time.mHostTime >= hostReference
                        ? AVAudioTime.seconds(forHostTime: time.mHostTime - hostReference)
                        : -AVAudioTime.seconds(forHostTime: hostReference - time.mHostTime)
                    self.bridge.processTapBuffer(
                        buffer, sample: sample, observedAt: clockReference.advanced(by: .seconds(offset))
                    )
                    if let failure = self.terminalFailure { throw failure }
                    workerState.lastDelivery = clock.now
                }
                if self.started.load(ordering: .acquiring),
                   let lastDelivery = workerState.lastDelivery, lastDelivery.duration(to: clock.now) >= .seconds(3) {
                    throw AudioFailure.capture
                }
            } catch {
                self.retireInput()
                self.bridge.failCaptureOnProcessingQueue(error as? AudioFailure ?? .conversion)
            }
        }
        timer = worker
        worker.resume()
    }

    // AVAudioFormat is immutable and used only by the worker after handoff.
    private final class WorkerState: @unchecked Sendable {
        let format: AVAudioFormat
        var lastDelivery: ContinuousClock.Instant?
        init(_ format: AVAudioFormat) { self.format = format }
    }

    private func validateInputChannels(_ channels: UInt32) throws {
        var address = Self.address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        try check(hal.propertySize(aggregate, &address, 0, nil, &size), operation: "input configuration size")
        let capacity = Int(size)
        guard capacity >= MemoryLayout<AudioBufferList>.size, capacity <= 4096 else { throw AudioFailure.capture }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try check(hal.readProperty(aggregate, &address, 0, nil, &size, storage), operation: "input configuration")
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard Int(size) <= capacity, buffers.count > 0,
              MemoryLayout<AudioBufferList>.size + (buffers.count - 1) * MemoryLayout<AudioBuffer>.stride <= Int(size),
              buffers.reduce(0, { $0 + Int($1.mNumberChannels) }) == Int(channels) else {
            throw AudioFailure.conversion
        }
    }

    private func readProperty<Value>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, into value: inout Value) throws {
        var address = property
        let expectedSize = UInt32(MemoryLayout<Value>.size)
        var size = expectedSize
        try withUnsafeMutablePointer(to: &value) { pointer in
            try check(hal.readProperty(object, &address, 0, nil, &size, pointer), operation: "read property")
        }
        guard size == expectedSize else { throw AudioFailure.capture }
    }

    private func listen(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, failure: AudioFailure) throws {
        var address = property
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.retired.load(ordering: .acquiring) else { return }
            self.retireInput()
            self.bridge.failCaptureOnProcessingQueue(failure)
        }
        try check(hal.addListener(object, &address, bridge.processingQueue, listener), operation: "add listener")
        listeners.append((object, property, listener))
    }

    private func close() {
        guard !didClose else { return }
        didClose = true
        if ioStarted, let ioProc {
            ioStarted = !cleaned(hal.stopIO(aggregate, ioProc), operation: "stop IO")
        }
        if let ioProc, cleaned(hal.destroyIOProc(aggregate, ioProc), operation: "destroy IOProc") {
            self.ioProc = nil
            ioStarted = false
        }
        // Destroying the registration prevents new entry. Keep the context and
        // device if an in-flight call cannot be shown to have drained.
        var callbacksDrained = ioProc == nil
        if callbacksDrained, let ring = ioRing?.takeUnretainedValue() {
            let deadline = ContinuousClock.now + .milliseconds(250)
            while TapInputCallbacksInFlight(ring.context) != 0, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            callbacksDrained = TapInputCallbacksInFlight(ring.context) == 0
        }

        listeners.removeAll { object, property, listener in
            var address = property
            return cleaned(
                hal.removeListener(object, &address, bridge.processingQueue, listener),
                operation: "remove listener"
            )
        }
        timer?.cancel()
        bridge.close()
        bridge.processingQueue.sync {}
        timer = nil
        // Successful IOProc destruction fences further HAL entry before the ring is released.
        // With any retained registration, keep the corresponding object and context alive.
        if callbacksDrained {
            ioRing?.release()
            ioRing = nil
            input.withLock { $0 = nil }
        }
        if callbacksDrained, !listeners.contains(where: { $0.0 == aggregate || $0.0 == ownedInputStream }),
           aggregate != kAudioObjectUnknown,
           cleaned(hal.destroyAggregate(aggregate), operation: "destroy aggregate") {
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if aggregate == kAudioObjectUnknown, !listeners.contains(where: { $0.0 == tap }),
           tap != kAudioObjectUnknown,
           cleaned(hal.destroyTap(tap), operation: "destroy tap") {
            tap = AudioObjectID(kAudioObjectUnknown)
        }
        disposed.store(
            callbacksDrained && listeners.isEmpty && aggregate == kAudioObjectUnknown && tap == kAudioObjectUnknown,
            ordering: .releasing
        )
    }

    private func checkRetired() throws {
        if retired.load(ordering: .acquiring) { throw CancellationError() }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func cleaned(_ status: OSStatus, operation: String) -> Bool {
        if status == noErr { return true }
        logger.error("HAL \(operation, privacy: .public): \(status, privacy: .public)")
        return false
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard cleaned(status, operation: operation) else { throw AudioFailure.capture }
    }
}
