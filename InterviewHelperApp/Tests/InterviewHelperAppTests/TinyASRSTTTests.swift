import Foundation
import NoteCore
import os
import XCTest
@testable import InterviewHelperApp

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

    // MARK: - Provider Readiness & Contract Tests

    func testProviderReadinessOutcomes() async {
        let unlinked = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: MockNativeLibrary(isLinked: false)
        )
        let unlinkedState = await unlinked.readiness(for: "ja-JP")
        if case .assetsInvalid = unlinkedState {
            // expected
        } else {
            XCTFail("Expected assetsInvalid when unlinked, got \(unlinkedState)")
        }

        let badVersion = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: MockNativeLibrary(version: 9)
        )
        let badVersionState = await badVersion.readiness(for: "ja-JP")
        if case .assetsInvalid = badVersionState {
            // expected
        } else {
            XCTFail("Expected assetsInvalid on ABI mismatch, got \(badVersionState)")
        }

        let missing = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .missing),
            nativeLibrary: MockNativeLibrary()
        )
        let missingState = await missing.readiness(for: "ja-JP")
        XCTAssertEqual(missingState, .assetsMissing)

        let unsupportedState = await missing.readiness(for: "en-US")
        XCTAssertEqual(unsupportedState, .unsupportedLocale)

        let listState = await missing.readiness(for: "ja,en")
        XCTAssertEqual(listState, .unsupportedLocale)

        let ready = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: MockNativeLibrary()
        )
        let readyState = await ready.readiness(for: "ja-JP")
        XCTAssertEqual(readyState, .ready)
        let permGranted = await ready.requestPermissionIfNeeded(for: "ja-JP")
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

        let session = try await provider.createSession(generation: 42, localeIdentifier: "ja-JP")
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

        let replay = try await STTReplayHarness.replay(chunks: chunks, through: session)
        XCTAssertEqual(replay.partials.count, 1)
        XCTAssertEqual(replay.partials[0].text, "志望動機")
        XCTAssertEqual(replay.finals.count, 1)
        XCTAssertEqual(replay.finals[0].text, "志望動機を教えてください。")
        XCTAssertEqual(replay.detectedQuestions.count, 1)
        XCTAssertEqual(replay.detectedQuestions[0].segment.text, "志望動機を教えてください。")

        // Idempotent second finish() and cancel() after finish().
        try await session.finish()
        await session.cancel()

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

        let session = try await provider.createSession(generation: 3, localeIdentifier: "ja-JP")
        let chunk = STTPCMChunk.float32Mono(
            generation: 3,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )

        do {
            try await session.append(chunk)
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
        let enteredPush = DispatchSemaphore(value: 0)
        let releasePush = DispatchSemaphore(value: 0)

        let library = MockNativeLibrary(
            log: log,
            pushHandler: { _, index in
                if index == 1 {
                    enteredPush.signal()
                    _ = releasePush.wait(timeout: .now() + 2.0)
                }
                return Data("[]".utf8)
            }
        )

        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: library
        )
        let session = try await provider.createSession(generation: 5, localeIdentifier: "ja-JP")

        let chunk = STTPCMChunk.float32Mono(
            generation: 5,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )

        let push1Task = Task { try? await session.append(chunk) }
        XCTAssertEqual(enteredPush.wait(timeout: .now() + 2.0), .success)

        // Queue a second chunk behind the in-flight push, then cancel while push #1 is running.
        let push2Task = Task { try? await session.append(chunk) }
        let cancelTask = Task { await session.cancel() }

        // Release push #1; cancel must wait for it, skip push #2, and then free handles in order.
        releasePush.signal()
        await push1Task.value
        await push2Task.value
        await cancelTask.value

        let entries = log.entries
        XCTAssertTrue(entries.contains("push:1:320"))
        XCTAssertFalse(entries.contains("push:2:320"), "Queued chunk after cancel must be discarded")
        let sessionFreeIndex = try XCTUnwrap(entries.firstIndex(of: "session_free"))
        let modelsFreeIndex = try XCTUnwrap(entries.firstIndex(of: "models_free"))
        XCTAssertLessThan(sessionFreeIndex, modelsFreeIndex)
    }

    func testBoundedQueueOverflowThrowsRuntimeFailure() async throws {
        let enteredPush = DispatchSemaphore(value: 0)
        let releasePush = DispatchSemaphore(value: 0)

        let library = MockNativeLibrary(
            pushHandler: { _, _ in
                enteredPush.signal()
                _ = releasePush.wait(timeout: .now() + 2.0)
                return Data("[]".utf8)
            }
        )
        let provider = TinyASRSTTProvider(
            assetLocator: StaticAssetLocator(availabilityValue: .ready(dummyAssetPaths)),
            nativeLibrary: library,
            configuration: TinyASRNativeConfiguration(maxQueuedChunks: 1)
        )
        let session = try await provider.createSession(generation: 8, localeIdentifier: "ja-JP")
        let chunk = STTPCMChunk.float32Mono(
            generation: 8,
            samples: [Float](repeating: 0.1, count: 320),
            streamTime: .zero,
            monotonicAnchor: ContinuousClock().now
        )

        let firstPush = Task { try? await session.append(chunk) }
        XCTAssertEqual(enteredPush.wait(timeout: .now() + 2.0), .success)

        // Second push exceeds maxQueuedChunks == 1 while first is in flight.
        do {
            try await session.append(chunk)
            XCTFail("Expected bounded queue overflow error")
        } catch let error as STTProviderError {
            if case .runtimeFailure = error {
                // expected
            } else {
                XCTFail("Expected runtimeFailure on overflow, got \(error)")
            }
        }

        releasePush.signal()
        await firstPush.value
        await session.cancel()
    }
}
