import AVFoundation
import Foundation
import NoteCore
import os
import XCTest
@testable import InterviewHelperApp

private struct GateState: Sendable {
    var resumed = false
    var timerTask: Task<Void, Never>?
}

final class TinyASRSTTTests: XCTestCase {
    // MARK: - Test Doubles

    private struct StaticAssetLocator: TinyASRAssetLocator {
        let availabilityValue: TinyASRAssetAvailability

        func availability(for localeIdentifier: String) async -> TinyASRAssetAvailability {
            availabilityValue
        }

        func installAssets(
            for localeIdentifier: String,
            onProgress: @escaping @Sendable (Double?) -> Void
        ) async throws {
            throw STTProviderError.assetsMissing
        }
    }

    private final class MockNativeLifecycleLog: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[String]>(initialState: [])

        func record(_ entry: String) {
            lock.withLock { $0.append(entry) }
        }

        var entries: [String] {
            lock.withLock { $0 }
        }
    }

    private final class MockNativeSession: TinyASRNativeSession {
        let languageCode: String?
        private let log: MockNativeLifecycleLog
        private let pushHandler: ([Float], Int) throws -> Data
        private let finishHandler: () throws -> Data
        private var pushCount = 0
        private var isDestroyed = false

        init(
            languageCode: String,
            log: MockNativeLifecycleLog,
            pushHandler: @escaping ([Float], Int) throws -> Data,
            finishHandler: @escaping () throws -> Data
        ) {
            self.languageCode = languageCode
            self.log = log
            self.pushHandler = pushHandler
            self.finishHandler = finishHandler
        }

        func push(samples: [Float]) throws -> Data {
            precondition(!Thread.isMainThread, "tinyASR push must never execute on main thread")
            pushCount += 1
            log.record("push:\(pushCount):\(samples.count)")
            return try pushHandler(samples, pushCount)
        }

        func finish() throws -> Data {
            precondition(!Thread.isMainThread, "tinyASR finish must never execute on main thread")
            log.record("finish")
            return try finishHandler()
        }

        func destroy() {
            guard !isDestroyed else { return }
            isDestroyed = true
            log.record("session_free")
        }
    }

    private final class MockNativeModels: TinyASRNativeModels {
        let supportedLanguages: [String]
        let chunkDurationMilliseconds: UInt32 = 320
        private let log: MockNativeLifecycleLog
        private let pushHandler: ([Float], Int) throws -> Data
        private let finishHandler: () throws -> Data
        private var isDestroyed = false

        init(
            supportedLanguages: [String] = ["ja"],
            log: MockNativeLifecycleLog,
            pushHandler: @escaping ([Float], Int) throws -> Data,
            finishHandler: @escaping () throws -> Data
        ) {
            self.supportedLanguages = supportedLanguages
            self.log = log
            self.pushHandler = pushHandler
            self.finishHandler = finishHandler
        }

        func createSession(
            languageCode: String,
            beamWidth: UInt32,
            lowCPU: Bool
        ) throws -> any TinyASRNativeSession {
            log.record("session_new:\(languageCode):beam=\(beamWidth):lowCPU=\(lowCPU)")
            return MockNativeSession(
                languageCode: languageCode,
                log: log,
                pushHandler: pushHandler,
                finishHandler: finishHandler
            )
        }

        func destroy() {
            guard !isDestroyed else { return }
            isDestroyed = true
            log.record("models_free")
        }
    }

    private final class MockNativeLibrary: TinyASRNativeLibrary, @unchecked Sendable {
        let isLinked: Bool
        let version: UInt32
        let supportedLanguages: [String]
        let log: MockNativeLifecycleLog
        private let pushHandler: @Sendable ([Float], Int) throws -> Data
        private let finishHandler: @Sendable () throws -> Data

        init(
            isLinked: Bool = true,
            version: UInt32 = TinyASRContractVersion.expectedAPIVersion,
            supportedLanguages: [String] = ["ja"],
            log: MockNativeLifecycleLog = MockNativeLifecycleLog(),
            pushHandler: @escaping @Sendable ([Float], Int) throws -> Data = { _, _ in Data("[]".utf8) },
            finishHandler: @escaping @Sendable () throws -> Data = { Data("[]".utf8) }
        ) {
            self.isLinked = isLinked
            self.version = version
            self.supportedLanguages = supportedLanguages
            self.log = log
            self.pushHandler = pushHandler
            self.finishHandler = finishHandler
        }

        func apiVersion() -> UInt32 { version }

        func loadModels(
            asrPath: String,
            vadPath: String,
            threadCount: UInt32
        ) throws -> any TinyASRNativeModels {
            precondition(!Thread.isMainThread, "tinyASR model load must never execute on main thread")
            log.record("load:\(threadCount)")
            return MockNativeModels(
                supportedLanguages: supportedLanguages,
                log: log,
                pushHandler: pushHandler,
                finishHandler: finishHandler
            )
        }
    }

    private var dummyAssetPaths: TinyASRAssetPaths {
        TinyASRAssetPaths(
            asrModelURL: URL(fileURLWithPath: "/tmp/ja.tzf"),
            vadModelURL: URL(fileURLWithPath: "/tmp/silero_vad.onnx")
        )
    }

    private struct TestTimeoutError: Error, LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    private final class AsyncSignal: @unchecked Sendable {
        private struct State {
            var signaled: Bool = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }

        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        func signal() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock { state in
                guard !state.signaled else { return [] }
                state.signaled = true
                let pending = state.waiters
                state.waiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume()
            }
        }

        func wait() async {
            if lock.withLock({ $0.signaled }) {
                return
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = lock.withLock { state in
                    if state.signaled {
                        return true
                    }
                    state.waiters.append(continuation)
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        }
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

    // MARK: - CI Native XCFramework Link Smoke Test

    func testCTinyASRNativeLinkAndPinnedVersionWhenRequired() {
        let requireLinked = ProcessInfo.processInfo.environment["INTERVIEW_HELPER_REQUIRE_TINYASR"] == "1"
        let library = CTinyASRNativeLibrary()
        if requireLinked || CTinyASRNativeLibrary.isLinkedInBuild {
            XCTAssertTrue(library.isLinked, "CTinyASR.xcframework must be linked in macOS CI")
            XCTAssertEqual(
                library.apiVersion(),
                TinyASRContractVersion.expectedAPIVersion,
                "Linked tinyasr_version() must match pinned C API v10"
            )
        }
    }

    func testFileSystemAssetLocatorMissingModelsFailsFastWithoutNetworkOrDownload() async throws {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-missing-\(UUID().uuidString)", isDirectory: true)
        let missingPaths = TinyASRAssetPaths(
            asrModelURL: missingDir.appendingPathComponent("ja.tzf"),
            vadModelURL: missingDir.appendingPathComponent("silero_vad.onnx")
        )
        let defaultLocator = FileSystemTinyASRAssetLocator()
        let explicitLocator = FileSystemTinyASRAssetLocator(paths: missingPaths)
        let library: any TinyASRNativeLibrary = CTinyASRNativeLibrary.isLinkedInBuild
            ? CTinyASRNativeLibrary()
            : MockNativeLibrary()

        let defaultProvider = TinyASRSTTProvider(assetLocator: defaultLocator, nativeLibrary: library)
        let explicitProvider = TinyASRSTTProvider(assetLocator: explicitLocator, nativeLibrary: library)

        let (defaultState, explicitState) = try await withTimeout(description: "missing asset readiness") {
            let s1 = await defaultProvider.readiness(for: "ja-JP")
            let s2 = await explicitProvider.readiness(for: "ja-JP")
            return (s1, s2)
        }
        XCTAssertEqual(defaultState, .assetsMissing)
        XCTAssertEqual(explicitState, .assetsMissing)

        do {
            _ = try await withTimeout(description: "createSession with absent model") {
                try await explicitProvider.createSession(generation: 1, localeIdentifier: "ja-JP")
            }
            XCTFail("Expected assetsMissing error when model files are absent")
        } catch let error as STTProviderError {
            XCTAssertEqual(error, .assetsMissing)
        }

        do {
            try await withTimeout(description: "installAssets without implicit download") {
                try await explicitProvider.installAssets(for: "ja-JP") { _ in }
            }
            XCTFail("Expected assetsMissing error from read-only filesystem locator")
        } catch let error as STTProviderError {
            XCTAssertEqual(error, .assetsMissing)
        }
    }

    func testNativeJapaneseFixtureProducesFinals() async throws {
        let env = ProcessInfo.processInfo.environment
        guard CTinyASRNativeLibrary.isLinkedInBuild,
              let asrPath = env["INTERVIEW_HELPER_TINYASR_MODEL_PATH"],
              let vadPath = env["INTERVIEW_HELPER_TINYASR_VAD_PATH"],
              let fixturePath = env["INTERVIEW_HELPER_TINYASR_FIXTURE"]
        else {
            if env["INTERVIEW_HELPER_REQUIRE_TINYASR_SMOKE"] == "1" {
                return XCTFail("Native smoke requires the arm64 runtime, verified models, and Japanese fixture")
            }
            throw XCTSkip("Native tinyASR smoke inputs are absent")
        }

        let fixture = try AVAudioFile(forReading: URL(fileURLWithPath: fixturePath))
        XCTAssertEqual(fixture.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(fixture.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: fixture.processingFormat, frameCapacity: AVAudioFrameCount(fixture.length)
        ))
        try fixture.read(into: buffer)
        let plane = try XCTUnwrap(buffer.floatChannelData?[0])
        let speech = Array(UnsafeBufferPointer(start: plane, count: Int(buffer.frameLength)))
        XCTAssertFalse(speech.isEmpty)
        let silence = [Float](repeating: 0, count: 16_000 * 4)
        let samples = [Float](repeating: 0, count: 3200) + speech + silence + speech + silence
        let provider = TinyASRSTTProvider(
            assetLocator: FileSystemTinyASRAssetLocator(paths: TinyASRAssetPaths(
                asrModelURL: URL(fileURLWithPath: asrPath),
                vadModelURL: URL(fileURLWithPath: vadPath)
            )),
            nativeLibrary: CTinyASRNativeLibrary()
        )
        let session = try await withTimeout(.seconds(15), description: "native model load") {
            try await provider.createSession(generation: 1, localeIdentifier: "ja-JP")
        }
        let finals = try await withTimeout(.seconds(45), description: "native Japanese decode and drain") {
            async let received: [STTTranscriptEvent] = {
                var finals: [STTTranscriptEvent] = []
                for try await event in session.events where event.isFinal { finals.append(event) }
                return finals
            }()
            for start in stride(from: 0, to: samples.count, by: 640) {
                try await session.append(.float32Mono(
                    generation: 1,
                    samples: Array(samples[start..<min(start + 640, samples.count)]),
                    streamTime: .microseconds(Int64(start) * 125 / 2),
                    monotonicAnchor: ContinuousClock().now
                ))
            }
            try await session.finish()
            return try await received
        }
        XCTAssertGreaterThanOrEqual(finals.count, 2)
        XCTAssertEqual(Set(finals.map(\.segmentID)).count, finals.count)
        XCTAssertTrue(finals.allSatisfy { $0.generation == 1 && !$0.range.isEmpty })
        XCTAssertTrue(zip(finals, finals.dropFirst()).allSatisfy { $0.range.upperBound <= $1.range.lowerBound })
        let text = finals.map(\.text).joined()
        XCTAssertTrue(text.contains("動機") || text.contains("ください"), "Unexpected Japanese finals: \(text)")
    }

    // MARK: - Provider Readiness & Contract Tests

    func testProviderReadinessOutcomes() async throws {
        let unlinked = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: MockNativeLibrary(isLinked: false)
        )
        let unlinkedState = try await withTimeout(description: "unlinked readiness") {
            await unlinked.readiness(for: "ja-JP")
        }
        if case .assetsInvalid = unlinkedState {
            // expected
        } else {
            XCTFail("Expected assetsInvalid when unlinked, got \(unlinkedState)")
        }

        let badVersion = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: MockNativeLibrary(version: 9)
        )
        let badVersionState = try await withTimeout(description: "badVersion readiness") {
            await badVersion.readiness(for: "ja-JP")
        }
        if case .assetsInvalid = badVersionState {
            // expected
        } else {
            XCTFail("Expected assetsInvalid on ABI mismatch, got \(badVersionState)")
        }

        let missing = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .missing),
            nativeLibrary: MockNativeLibrary()
        )
        let (missingState, unsupportedState, listState) = try await withTimeout(description: "missing/locale readiness") {
            let s1 = await missing.readiness(for: "ja-JP")
            let s2 = await missing.readiness(for: "en-US")
            let s3 = await missing.readiness(for: "ja,en")
            return (s1, s2, s3)
        }
        XCTAssertEqual(missingState, .assetsMissing)
        XCTAssertEqual(unsupportedState, .unsupportedLocale)
        XCTAssertEqual(listState, .unsupportedLocale)

        let ready = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: MockNativeLibrary()
        )
        let (readyState, permGranted) = try await withTimeout(description: "ready state and permission") {
            let s = await ready.readiness(for: "ja-JP")
            let p = await ready.requestPermissionIfNeeded(for: "ja-JP")
            return (s, p)
        }
        XCTAssertEqual(readyState, .ready)
        XCTAssertTrue(permGranted)
    }

    // MARK: - Worker Serialization, Schema Validation & Teardown Order Tests

    func testWorkerSerializesInferenceAndDestroysSessionStrictlyBeforeModels() async throws {
        let log = MockNativeLifecycleLog()
        let library = MockNativeLibrary(
            log: log,
            pushHandler: { _, index in
                if index == 1 {
                    return Data(#"[{"type":"partial","open":[{"text":"志望動機","start":0.10,"end":0.50}],"tail":[]}]"#.utf8)
                }
                return Data("[]".utf8)
            },
            finishHandler: {
                Data(#"[{"type":"eou","at":1.20,"p":0.95},{"type":"commit","words":[{"text":"志望動機を","start":0.10,"end":0.60},{"text":"教えてください。","start":0.60,"end":1.20,"join":true}]}]"#.utf8)
            }
        )

        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: library,
            configuration: TinyASRNativeConfiguration(threadCount: 2, beamWidth: 4, lowCPU: false)
        )

        let session = try await withTimeout(description: "create tinyASR session") {
            try await provider.createSession(generation: 42, localeIdentifier: "ja-JP")
        }
        XCTAssertEqual(session.providerID, .tinyASR)
        XCTAssertEqual(session.generation, 42)
        XCTAssertEqual(session.requiredPCMFormat, .tinyASR16kMonoFloat32)

        let origin = ContinuousClock().now
        let chunks = [
            STTPCMChunk.float32Mono(
                generation: 42,
                samples: [Float](repeating: 0.2, count: 16_000),
                streamTime: .zero,
                monotonicAnchor: origin.advanced(by: .seconds(1))
            ),
            STTPCMChunk.float32Mono(
                generation: 42,
                samples: [Float](repeating: 0.0, count: 16_000),
                streamTime: .seconds(1),
                monotonicAnchor: origin.advanced(by: .seconds(2))
            ),
        ]

        let replay = try await withTimeout(description: "replay chunks through tinyASR session") {
            try await STTReplayHarness.replay(chunks: chunks, through: session)
        }
        XCTAssertEqual(replay.partials.count, 1)
        XCTAssertEqual(replay.partials[0].text, "志望動機")
        XCTAssertEqual(replay.finals.count, 1)
        XCTAssertEqual(replay.finals[0].text, "志望動機を教えてください。")
        XCTAssertEqual(replay.detectedQuestions.count, 1)
        XCTAssertEqual(replay.detectedQuestions[0].segment.text, "志望動機を教えてください。")

        // Idempotent second finish() and cancel() after finish().
        try await withTimeout(description: "idempotent finish and cancel") {
            try await session.finish()
            await session.cancel()
        }

        // Verify strict teardown ordering: session_free MUST occur before models_free.
        let entries = log.entries
        let sessionFreeIndex = try XCTUnwrap(entries.firstIndex(of: "session_free"))
        let modelsFreeIndex = try XCTUnwrap(entries.firstIndex(of: "models_free"))
        XCTAssertLessThan(sessionFreeIndex, modelsFreeIndex)
    }

    func testWorkerPropagatesSchemaErrorAndFreesHandlesCleanly() async throws {
        let log = MockNativeLifecycleLog()
        let library = MockNativeLibrary(
            log: log,
            pushHandler: { _, _ in
                Data(#"[{"type":"drifted_unknown_event"}]"#.utf8)
            }
        )
        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: library
        )

        let session = try await withTimeout(description: "create session for schema error test") {
            try await provider.createSession(generation: 3, localeIdentifier: "ja-JP")
        }
        let chunk = STTPCMChunk.float32Mono(
            generation: 3,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )

        do {
            try await withTimeout(description: "append schema-drifted chunk") {
                try await session.append(chunk)
            }
            XCTFail("Expected schema failure")
        } catch let error as STTProviderError {
            if case .runtimeFailure = error {
                // expected
            } else {
                XCTFail("Expected runtimeFailure, got \(error)")
            }
        }

        let entries = log.entries
        let sessionFreeIndex = try XCTUnwrap(entries.firstIndex(of: "session_free"))
        let modelsFreeIndex = try XCTUnwrap(entries.firstIndex(of: "models_free"))
        XCTAssertLessThan(sessionFreeIndex, modelsFreeIndex)
    }

    func testCancelWaitsForInFlightPushBeforeFreeingAndSkipsQueuedChunks() async throws {
        let log = MockNativeLifecycleLog()
        let enteredPush = AsyncSignal()
        let releasePush = DispatchSemaphore(value: 0)
        defer { releasePush.signal() }

        let library = MockNativeLibrary(
            log: log,
            pushHandler: { _, index in
                if index == 1 {
                    enteredPush.signal()
                    _ = releasePush.wait(timeout: .now() + 5.0)
                }
                return Data("[]".utf8)
            }
        )

        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: library
        )
        let session = try await withTimeout(description: "create session for cancel test") {
            try await provider.createSession(generation: 5, localeIdentifier: "ja-JP")
        }

        let chunk = STTPCMChunk.float32Mono(
            generation: 5,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )

        let push1Task = Task { try? await session.append(chunk) }
        try await withTimeout(description: "worker entering push #1") {
            await enteredPush.wait()
        }

        // Queue a second chunk behind the in-flight push, then cancel while push #1 is running.
        let push2Task = Task { try? await session.append(chunk) }
        await Task.yield()

        let eventsClosed = Task<Void, Never> {
            do {
                for try await _ in session.events {}
            } catch {}
        }
        let cancelTask = Task { await session.cancel() }

        // Ensure cancel() has transitioned lifecycle phase before releasing push #1 so push #2 is deterministically skipped.
        try await withTimeout(description: "cancel closing event stream") {
            await eventsClosed.value
        }

        releasePush.signal()
        try await withTimeout(description: "draining push1, push2, and cancel") {
            await push1Task.value
            await push2Task.value
            await cancelTask.value
        }

        let entries = log.entries
        XCTAssertTrue(entries.contains("push:1:320"))
        XCTAssertFalse(entries.contains("push:2:320"), "Queued chunk after cancel must be discarded")
        let sessionFreeIndex = try XCTUnwrap(entries.firstIndex(of: "session_free"))
        let modelsFreeIndex = try XCTUnwrap(entries.firstIndex(of: "models_free"))
        XCTAssertLessThan(sessionFreeIndex, modelsFreeIndex)
    }

    func testStalledTranscriptConsumerReceivesFinalLossDiscontinuity() async throws {
        let native = MockNativeLibrary(pushHandler: { _, index in
            let time = Double(index) / 50
            return Data("""
                [{"type":"commit","words":[{"text":"質問","start":\(time),"end":\(time + 0.01)}]}]
                """.utf8)
        })
        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: native
        )
        try await withTimeout(description: "fill and drain a stalled tinyASR transcript queue") {
            let session = try await provider.createSession(generation: 1, localeIdentifier: "ja-JP")
            let anchor = ContinuousClock().now
            for index in 0..<80 {
                try await session.append(.float32Mono(
                    generation: 1, samples: [Float](repeating: 0, count: 320),
                    streamTime: .milliseconds(index * 20), monotonicAnchor: anchor + .milliseconds(index * 20)
                ))
            }
            try await session.finish()
            var finals: [UInt64] = []
            do {
                for try await event in session.events where event.isFinal { finals.append(event.segmentID) }
                XCTFail("An undeliverable final must terminate with discontinuity")
            } catch let error as STTProviderError {
                XCTAssertEqual(error, .discontinuity)
            }
            XCTAssertEqual(finals, (1...64).map(UInt64.init))
        }
    }

    func testBoundedQueueOverflowThrowsRuntimeFailure() async throws {
        let enteredPush = AsyncSignal()
        let releasePush = DispatchSemaphore(value: 0)
        defer { releasePush.signal() }

        let library = MockNativeLibrary(
            pushHandler: { _, _ in
                enteredPush.signal()
                _ = releasePush.wait(timeout: .now() + 5.0)
                return Data("[]".utf8)
            }
        )
        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: library,
            configuration: TinyASRNativeConfiguration(maxQueuedChunks: 1)
        )
        let session = try await withTimeout(description: "create session for overflow test") {
            try await provider.createSession(generation: 8, localeIdentifier: "ja-JP")
        }
        let chunk = STTPCMChunk.float32Mono(
            generation: 8,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )

        let firstPush = Task { try? await session.append(chunk) }
        try await withTimeout(description: "worker entering first push") {
            await enteredPush.wait()
        }

        let eventsErrorTask = Task<(any Error)?, Never> {
            do {
                for try await _ in session.events {}
                return nil
            } catch {
                return error
            }
        }

        // Second push exceeds maxQueuedChunks == 1 while first is in flight;
        // failAndClose terminates session.events immediately before draining workerQueue.
        let secondPush = Task<Result<Void, Error>, Never> {
            do {
                try await session.append(chunk)
                return .success(())
            } catch {
                return .failure(error)
            }
        }

        let streamError = try await withTimeout(description: "overflow terminating event stream") {
            await eventsErrorTask.value
        }
        if case .runtimeFailure = streamError as? STTProviderError {
            // expected
        } else {
            XCTFail("Expected runtimeFailure on event stream, got \(String(describing: streamError))")
        }

        releasePush.signal()

        let secondResult = try await withTimeout(description: "overflowing append returning error") {
            await secondPush.value
        }
        switch secondResult {
        case .success:
            XCTFail("Expected bounded queue overflow error")
        case .failure(let error as STTProviderError):
            if case .runtimeFailure = error {
                // expected
            } else {
                XCTFail("Expected runtimeFailure on overflow, got \(error)")
            }
        case .failure(let error):
            XCTFail("Expected runtimeFailure on overflow, got \(error)")
        }

        try await withTimeout(description: "draining firstPush and cancel") {
            await firstPush.value
            await session.cancel()
        }
    }
}
