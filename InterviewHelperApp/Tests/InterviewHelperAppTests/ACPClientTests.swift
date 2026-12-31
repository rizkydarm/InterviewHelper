import Foundation
import XCTest
import NoteCore
@testable import InterviewHelperApp
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ACPClientTests: XCTestCase {
    // MARK: - Test doubles

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ initialValue: Value) {
            self.value = initialValue
        }

        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    private final class FakeACPChild: ACPChildProcess, @unchecked Sendable {
        let events: AsyncStream<ACPChildEvent>
        private let continuation: AsyncStream<ACPChildEvent>.Continuation
        private let clock = ACPDispatchClock()
        private let lock = NSLock()

        var dispatchClock: ACPDispatchClock? {
            clock
        }

        private var writtenChunks: [Data] = []
        private var writeDecoder = ACPFrameDecoder()
        private var decodedWrites: [ACPFrame] = []
        private var terminated = false
        private var onWriteHandler: (@Sendable (ACPFrame, FakeACPChild) -> Void)?
        private var beforeWriteHook: (@Sendable (Data) async throws -> Void)?
        private var afterDispatchHook: (@Sendable (Data) async throws -> Void)?
        private var beforeTerminateHook: (@Sendable (FakeACPChild) async -> Void)?
        private var writeError: Error?

        init(
            beforeWrite: (@Sendable (Data) async throws -> Void)? = nil,
            afterDispatch: (@Sendable (Data) async throws -> Void)? = nil,
            beforeTerminate: (@Sendable (FakeACPChild) async -> Void)? = nil,
            onWrite: (@Sendable (ACPFrame, FakeACPChild) -> Void)? = nil
        ) {
            let (stream, continuation) = AsyncStream<ACPChildEvent>.makeStream()
            self.events = stream
            self.continuation = continuation
            self.beforeWriteHook = beforeWrite
            self.afterDispatchHook = afterDispatch
            self.beforeTerminateHook = beforeTerminate
            self.onWriteHandler = onWrite
        }

        func setOnWrite(_ handler: (@Sendable (ACPFrame, FakeACPChild) -> Void)?) {
            withLock {
                onWriteHandler = handler
            }
        }

        func setBeforeWrite(_ handler: (@Sendable (Data) async throws -> Void)?) {
            withLock {
                beforeWriteHook = handler
            }
        }

        func setWriteError(_ error: Error?) {
            withLock {
                writeError = error
            }
        }

        var isTerminated: Bool {
            withLock { terminated }
        }

        var sentFrames: [ACPFrame] {
            withLock { decodedWrites }
        }

        var rawWrittenData: Data {
            withLock {
                writtenChunks.reduce(into: Data()) { $0.append($1) }
            }
        }

        func write(_ data: Data, shouldSend: @escaping @Sendable () -> Bool) async throws {
            let hook = withLock { beforeWriteHook }
            if let hook {
                try await hook(data)
            }

            let (errorToThrow, frames, handler) = withLock { () -> (Error?, [ACPFrame], (@Sendable (ACPFrame, FakeACPChild) -> Void)?) in
                if let writeError {
                    return (writeError, [], nil)
                }
                if terminated {
                    return (MatchTransportError.processFailed, [], nil)
                }
                guard shouldSend() else {
                    return (CancellationError(), [], nil)
                }
                writtenChunks.append(data)
                let newlyDecoded = (try? writeDecoder.append(data)) ?? []
                decodedWrites.append(contentsOf: newlyDecoded)
                return (nil, newlyDecoded, onWriteHandler)
            }

            if let errorToThrow {
                throw errorToThrow
            }
            let afterHook = withLock { afterDispatchHook }
            if let afterHook {
                try await afterHook(data)
            }
            if let handler {
                for frame in frames {
                    handler(frame, self)
                }
            }
        }

        func emitStdout(_ string: String) {
            emitStdout(Data(string.utf8))
        }

        func emitStdout(_ data: Data) {
            let captureEpoch = clock.currentEpoch()
            continuation.yield(.stdout(data, captureEpoch: captureEpoch))
        }

        func emitSplitStdout(_ string: String, chunkSize: Int) {
            let bytes = Array(string.utf8)
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + max(1, chunkSize), bytes.count)
                let captureEpoch = clock.currentEpoch()
                continuation.yield(.stdout(Data(bytes[offset..<end]), captureEpoch: captureEpoch))
                offset = end
            }
        }

        func emitExit(_ code: Int32) {
            continuation.yield(.exited(code))
            continuation.finish()
        }

        func terminate() async {
            let hook = withLock { beforeTerminateHook }
            if let hook {
                await hook(self)
            }
            withLock {
                terminated = true
            }
            continuation.finish()
        }

        private func withLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    private final class FakeACPChildFactory: ACPChildFactory, @unchecked Sendable {
        private let lock = NSLock()
        private var resolvedPath: String?
        private var childBuilder: @Sendable (Int) -> FakeACPChild
        private var spawnedChildren: [FakeACPChild] = []
        private var spawnedPaths: [String] = []

        init(
            resolvedPath: String? = "/opt/homebrew/bin/agy",
            childBuilder: @escaping @Sendable (Int) -> FakeACPChild
        ) {
            self.resolvedPath = resolvedPath
            self.childBuilder = childBuilder
        }

        var children: [FakeACPChild] {
            withLock { spawnedChildren }
        }

        var spawnCount: Int {
            withLock { spawnedChildren.count }
        }

        func resolveExecutable(preferredPath: String?) -> String? {
            withLock {
                resolvedPath
            }
        }

        func spawn(executablePath: String) throws -> ACPChildSpawnResult {
            let (child, index) = withLock { () -> (FakeACPChild, Int) in
                let idx = spawnedChildren.count
                let child = childBuilder(idx)
                spawnedChildren.append(child)
                spawnedPaths.append(executablePath)
                return (child, idx)
            }
            return ACPChildSpawnResult(child: child, workingDirectoryPath: "/tmp/fake-empty-acp-\(index)")
        }

        private func withLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    // MARK: - Helpers

    private static func rpcIDJSON(_ id: ACPRPCID) -> String {
        switch id {
        case .int(let value):
            return "\(value)"
        case .string(let value):
            return "\"\(value)\""
        }
    }

    private static func handleStandardHandshake(
        _ frame: ACPFrame,
        on child: FakeACPChild,
        sessionID: String = "sess-1",
        modelID: String = "gemini-helium-medium",
        splitChunkSize: Int? = nil
    ) -> Bool {
        guard case .request(let id, let method, _) = frame else {
            return false
        }
        let idStr = rpcIDJSON(id)
        let response: String
        switch method {
        case "initialize":
            response = "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"protocolVersion\":1}}\n"
        case "session/new":
            response = "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"sessionId\":\"\(sessionID)\"}}\n"
        case "session/set_model":
            response = "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"modelId\":\"\(modelID)\"}}\n"
        default:
            return false
        }
        if let splitChunkSize {
            child.emitSplitStdout(response, chunkSize: splitChunkSize)
        } else {
            child.emitStdout(response)
        }
        return true
    }

    private func sampleNotesAndRequest() -> (notes: [Note], request: MatchRequest) {
        let md = """
        ## LOCAL_TITLE_SENTINEL_A
        Q: 月面図書館ではどんな工夫をしましたか？
        Keywords: LOCAL_KEYWORD_SENTINEL_A
        - LOCAL_STARTER_SENTINEL_A
        ---
        LOCAL_ANSWER_SENTINEL_A

        ## LOCAL_MISSING_Q_SENTINEL
        Keywords: LOCAL_NO_Q_KW
        - LOCAL_NO_Q_STARTER
        ---
        LOCAL_NO_Q_ANSWER

        ## LOCAL_TITLE_SENTINEL_B
        Q: 困難な障害をどう切り抜けましたか？
        Keywords: LOCAL_KEYWORD_SENTINEL_B
        - LOCAL_STARTER_SENTINEL_B
        ---
        LOCAL_ANSWER_SENTINEL_B
        """
        let notes = MarkdownNoteParser.parse(md).notes
        let entries = notes.compactMap(\.questionEntry)
        let request = MatchRequest(
            transcript: "月面図書館での工夫について教えてください",
            questions: entries
        )
        return (notes, request)
    }

    private static func waitUntilCondition(
        timeout: Duration = .seconds(2),
        pollIntervalNanoseconds: UInt64 = 2_000_000,
        condition: @Sendable () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now.advanced(by: timeout)
        while !condition() {
            if Task<Never, Never>.isCancelled || clock.now >= deadline {
                return false
            }
            try? await Task<Never, Never>.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }

    private static func waitUntilAsyncCondition(
        timeout: Duration = .seconds(2),
        pollIntervalNanoseconds: UInt64 = 2_000_000,
        condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline: ContinuousClock.Instant = clock.now.advanced(by: timeout)
        while !(await condition()) {
            if Task<Never, Never>.isCancelled || clock.now >= deadline {
                return false
            }
            try? await Task<Never, Never>.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }

    private func waitForStatus(
        _ expected: ACPStatus,
        in stream: AsyncStream<ACPStatus>
    ) async -> [ACPStatus] {
        var seen: [ACPStatus] = []
        for await status in stream {
            seen.append(status)
            if status == expected {
                return seen
            }
        }
        return seen
    }

    private func fastTestConfig(
        cancelDrainNS: UInt64 = 50_000_000,
        handshakeNS: UInt64 = 500_000_000,
        backoffNS: [UInt64] = [10_000_000, 20_000_000],
        maxFailures: Int = 3
    ) -> ACPClientConfiguration {
        ACPClientConfiguration(
            maxFrameBytes: ACPProtocolConstants.defaultMaxFrameBytes,
            maxResponseBytes: ACPProtocolConstants.defaultMaxResponseBytes,
            cancelDrainTimeoutNanoseconds: cancelDrainNS,
            handshakeTimeoutNanoseconds: handshakeNS,
            backoffNanoseconds: backoffNS,
            maxConsecutiveRecoveryFailures: maxFailures
        )
    }

    // MARK: - Tests

    func testExecutableDiscoveryOrderAndExecutabilityChecks() {
        let executableSet: Set<String> = [
            "/custom/bin/agy",
            "/env/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]

        let discovery = ACPExecutableDiscovery(
            environment: ["PATH": "/nonexistent:/env/bin"],
            knownPaths: ["/opt/homebrew/bin/agy", "/usr/local/bin/agy"],
            isExecutableFile: { executableSet.contains($0) }
        )

        XCTAssertEqual(discovery.resolve(preferredPath: "/custom/bin/agy"), "/custom/bin/agy")
        XCTAssertEqual(discovery.resolve(preferredPath: "relative/agy"), "/env/bin/agy")
        XCTAssertEqual(discovery.resolve(preferredPath: nil), "/env/bin/agy")

        let knownOnly = ACPExecutableDiscovery(
            environment: ["PATH": "/missing"],
            knownPaths: ["/opt/homebrew/bin/agy", "/usr/local/bin/agy"],
            isExecutableFile: { $0 == "/usr/local/bin/agy" }
        )
        XCTAssertEqual(knownOnly.resolve(preferredPath: nil), "/usr/local/bin/agy")

        let none = ACPExecutableDiscovery(
            environment: ["PATH": "/missing"],
            knownPaths: ["/opt/homebrew/bin/agy", "/usr/local/bin/agy"],
            isExecutableFile: { _ in false }
        )
        XCTAssertNil(none.resolve(preferredPath: "/not/found"))
    }

    func testMissingCLISurfacesStatusAndMatchReturnsUnavailable() async {
        let factory = FakeACPChildFactory(resolvedPath: nil) { _ in FakeACPChild() }
        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())

        let stream = await client.start(generation: 1, cliPath: nil)
        let seen = await waitForStatus(.missingCLI, in: stream)
        XCTAssertEqual(seen.last, .missingCLI)
        XCTAssertEqual(factory.spawnCount, 0)

        let (_, request) = sampleNotesAndRequest()
        do {
            _ = try await client.match(request)
            XCTFail("Expected unavailable error")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .unavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        await client.stop(generation: 2)
    }

    func testSplitFramesUnrelatedNotificationsOrderedChunksAndPrivacyBoundary() async throws {
        let factory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-live", splitChunkSize: 7) {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                let idStr = Self.rpcIDJSON(id)
                let wire =
                    "{\"jsonrpc\":\"2.0\",\"method\":\"$/progress\",\"params\":{\"value\":1}}\n" +
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-live\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"internal thought\"}}}}\n" +
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-other\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"WRONG_SESSION\"}}}}\n" +
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-live\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\"}}}}\n" +
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-live\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"\\\"alternatives\\\":[\\\"n003\\\"],\\\"confidence\\\":0.87}\"}}}}\n" +
                    "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                child.emitSplitStdout(wire, chunkSize: 5)
            }
        }

        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())
        let stream = await client.start(generation: 1, cliPath: nil)
        let seen = await waitForStatus(.ready, in: stream)
        XCTAssertEqual(seen.last, .ready)

        let (_, request) = sampleNotesAndRequest()
        let selection1 = try await client.match(request)
        XCTAssertEqual(selection1.matchedID.rawValue, "n001")
        XCTAssertEqual(selection1.alternatives.map(\.rawValue), ["n003"])
        XCTAssertEqual(selection1.confidence, 0.87, accuracy: 1e-12)

        // Second match reuses the same healthy child process and session.
        let selection2 = try await client.match(request)
        XCTAssertEqual(selection2.matchedID.rawValue, "n001")
        XCTAssertEqual(factory.spawnCount, 1)

        // Inspect all outbound bytes written to stdin for privacy and handshake contract.
        let child = try XCTUnwrap(factory.children.first)
        let sentMethods = child.sentFrames.compactMap { frame -> String? in
            if case .request(_, let method, _) = frame { return method }
            return nil
        }
        XCTAssertEqual(
            sentMethods,
            ["initialize", "session/new", "session/set_model", "session/prompt", "session/prompt"]
        )

        let outboundText = try XCTUnwrap(String(data: child.rawWrittenData, encoding: .utf8))
        let forbiddenSentinels = [
            "LOCAL_TITLE_SENTINEL_A",
            "LOCAL_KEYWORD_SENTINEL_A",
            "LOCAL_STARTER_SENTINEL_A",
            "LOCAL_ANSWER_SENTINEL_A",
            "LOCAL_MISSING_Q_SENTINEL",
            "LOCAL_NO_Q_KW",
            "LOCAL_NO_Q_STARTER",
            "LOCAL_NO_Q_ANSWER",
            "LOCAL_TITLE_SENTINEL_B",
            "LOCAL_KEYWORD_SENTINEL_B",
            "LOCAL_STARTER_SENTINEL_B",
            "LOCAL_ANSWER_SENTINEL_B",
        ]
        for sentinel in forbiddenSentinels {
            XCTAssertFalse(outboundText.contains(sentinel), "Sentinel leaked over ACP wire: \(sentinel)")
        }

        await client.stop(generation: 2)
        XCTAssertTrue(child.isTerminated)
    }

    func testInvalidModelOutputPropagatesMatchResponseErrorAndKeepsSessionReady() async throws {
        let promptCounter = LockedBox(0)

        let factory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child) {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                let current = promptCounter.withLock { count -> Int in
                    count += 1
                    return count
                }

                let idStr = Self.rpcIDJSON(id)
                let text = current == 1
                    ? "{\\\"matched_id\\\":\\\"n999\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.5}"
                    : "{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}"
                let wire =
                    "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"\(text)\"}}}}\n" +
                    "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                child.emitStdout(wire)
            }
        }

        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())
        let stream = await client.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream)

        let (_, request) = sampleNotesAndRequest()
        do {
            _ = try await client.match(request)
            XCTFail("Expected MatchResponseError.invalidMatchedID")
        } catch let error as MatchResponseError {
            XCTAssertEqual(error, .invalidMatchedID)
        }

        let second = try await client.match(request)
        XCTAssertEqual(second.matchedID.rawValue, "n001")
        XCTAssertEqual(factory.spawnCount, 1)

        await client.stop(generation: 2)
    }

    func testInvalidRequestRejectedBeforeIO() async throws {
        let factory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                _ = Self.handleStandardHandshake(frame, on: child)
            }
        }

        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())
        let stream = await client.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream)

        let (_, validRequest) = sampleNotesAndRequest()
        let firstEntry = try XCTUnwrap(validRequest.questions.first)
        let invalidRequests = [
            MatchRequest(transcript: "   \n", questions: validRequest.questions),
            MatchRequest(transcript: "質問", questions: []),
            MatchRequest(transcript: "質問", questions: [firstEntry, firstEntry]),
        ]

        for invalid in invalidRequests {
            do {
                _ = try await client.match(invalid)
                XCTFail("Expected protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
        }

        let child = try XCTUnwrap(factory.children.first)
        let promptFrames = child.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            return false
        }
        XCTAssertTrue(promptFrames.isEmpty)

        await client.stop(generation: 2)
    }

    func testCrashMidTurnFailsImmediatelyRecoversWithBackoffAndNeverReplays() async throws {
        let factory = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-\(spawnIndex)") {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                if spawnIndex == 0 {
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\"}}}}\n")
                    child.emitExit(137)
                } else {
                    let idStr = Self.rpcIDJSON(id)
                    let wire =
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.92}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    child.emitStdout(wire)
                }
            }
        }

        let client = ACPClient(
            childFactory: factory,
            configuration: fastTestConfig(backoffNS: [5_000_000, 10_000_000])
        )
        let stream = await client.start(generation: 1, cliPath: nil)
        var iterator = stream.makeAsyncIterator()

        var reachedReady = false
        while let status = await iterator.next() {
            if status == .ready {
                reachedReady = true
                break
            }
        }
        XCTAssertTrue(reachedReady)

        let (_, request) = sampleNotesAndRequest()
        do {
            _ = try await client.match(request)
            XCTFail("Expected processFailed on mid-turn crash")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .processFailed)
        }

        var recoveredReady = false
        while let status = await iterator.next() {
            if status == .ready {
                recoveredReady = true
                break
            }
        }
        XCTAssertTrue(recoveredReady)
        XCTAssertEqual(factory.spawnCount, 2)

        // Verify expired question was NOT replayed automatically on the recovered child.
        let recoveredChild = factory.children[1]
        let replayedPrompts = recoveredChild.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            return false
        }
        XCTAssertTrue(replayedPrompts.isEmpty)

        // Future question succeeds on recovered child.
        let futureResult = try await client.match(request)
        XCTAssertEqual(futureResult.matchedID.rawValue, "n003")

        await client.stop(generation: 2)
    }

    func testCancellationQuarantinesOutputDrainsAndAllowsNextTurn() async throws {
        struct CancelState {
            var firstPromptRPCID: ACPRPCID?
            var firstChildRef: FakeACPChild?
            var promptCounter: Int = 0
        }
        let stateBox = LockedBox(CancelState())

        let factory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child) {
                    return
                }
                if case .notification(let method, _) = frame, method == "session/cancel" {
                    // Leave quarantined briefly so caller can observe .unavailable before terminal arrives.
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                let idx = stateBox.withLock { state -> Int in
                    state.promptCounter += 1
                    if state.promptCounter == 1 {
                        state.firstPromptRPCID = id
                        state.firstChildRef = child
                    }
                    return state.promptCounter
                }

                if idx == 1 {
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\"}}}}\n"
                    )
                } else {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.95}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client = ACPClient(
            childFactory: factory,
            configuration: fastTestConfig(cancelDrainNS: 500_000_000)
        )
        let stream = await client.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream)

        let (_, request) = sampleNotesAndRequest()
        let matchTask = Task {
            try await client.match(request)
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        matchTask.cancel()

        do {
            _ = try await matchTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // While still draining cancel (quarantined), a new match immediately returns .unavailable.
        do {
            _ = try await client.match(request)
            XCTFail("Expected .unavailable while quarantined")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .unavailable)
        }

        // Now deliver stale chunk + terminal cancelled response to complete drain cleanly.
        let (childOpt, rpcIDOpt) = stateBox.withLock { ($0.firstChildRef, $0.firstPromptRPCID) }
        let child = try XCTUnwrap(childOpt)
        let rpcID = try XCTUnwrap(rpcIDOpt)
        let idStr = Self.rpcIDJSON(rpcID)
        child.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"STALE_CHUNK\"}}}}\n" +
            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"cancelled\"}}\n"
        )

        try await Task.sleep(nanoseconds: 30_000_000)

        let nextResult = try await client.match(request)
        XCTAssertEqual(nextResult.matchedID.rawValue, "n001")
        XCTAssertEqual(factory.spawnCount, 1)

        let sawCancel = child.sentFrames.contains { frame in
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        }
        XCTAssertTrue(sawCancel)

        await client.stop(generation: 2)
    }

    func testStuckCancellationDrainWatchdogRetiresChildAndRecovers() async throws {
        let factory = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-\(spawnIndex)") {
                    return
                }
                // Spawn 0 intentionally never replies to session/prompt or session/cancel.
                if spawnIndex > 0, case .request(let id, let method, _) = frame, method == "session/prompt" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.88}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client = ACPClient(
            childFactory: factory,
            configuration: fastTestConfig(cancelDrainNS: 25_000_000, backoffNS: [10_000_000])
        )
        let stream = await client.start(generation: 1, cliPath: nil)
        var iterator = stream.makeAsyncIterator()

        while let status = await iterator.next() {
            if status == .ready { break }
        }

        let (_, request) = sampleNotesAndRequest()
        let stuckTask = Task {
            try await client.match(request)
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        stuckTask.cancel()
        do {
            _ = try await stuckTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Wait for drain watchdog retirement and recovery to .ready on fresh child.
        var recovered = false
        while let status = await iterator.next() {
            if status == .ready {
                recovered = true
                break
            }
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(factory.spawnCount, 2)
        XCTAssertTrue(factory.children[0].isTerminated)

        let selection = try await client.match(request)
        XCTAssertEqual(selection.matchedID.rawValue, "n001")

        await client.stop(generation: 2)
    }

    func testStaleGenerationsAreIgnoredAndRestartRetiresHealthyChild() async throws {
        let factory = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                _ = Self.handleStandardHandshake(frame, on: child, sessionID: "sess-\(spawnIndex)")
            }
        }

        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())
        let stream2 = await client.start(generation: 2, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream2)
        XCTAssertEqual(factory.spawnCount, 1)

        // Stale start (generation 1 < 2) returns an immediately finished stream.
        let staleStream = await client.start(generation: 1, cliPath: nil)
        var staleStatuses: [ACPStatus] = []
        for await status in staleStream {
            staleStatuses.append(status)
        }
        XCTAssertTrue(staleStatuses.isEmpty)
        XCTAssertEqual(factory.spawnCount, 1)

        // Stale stop (generation 2 <= 2) is ignored; child remains alive.
        await client.stop(generation: 2)
        XCTAssertFalse(factory.children[0].isTerminated)

        // Restart (generation 3 > 2) retires the healthy child and spawns a new one.
        let stream3 = await client.restart(generation: 3, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream3)
        XCTAssertEqual(factory.spawnCount, 2)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(factory.children[0].isTerminated)
        XCTAssertFalse(factory.children[1].isTerminated)

        // Newer stop (generation 4) tears down and is idempotent on repeat stop (generation 5).
        await client.stop(generation: 4)
        XCTAssertTrue(factory.children[1].isTerminated)
        await client.stop(generation: 5)
    }

    func testPermissionRequestIsDeniedAndFailsTurnWithProtocolFailure() async throws {
        let expectedDenial: ACPFrame = .response(
            id: .int(77),
            result: .object(["outcome": .object(["outcome": .string("cancelled")])])
        )
        let permissionEmitted = LockedBox(false)

        let waitForDenial: @Sendable (FakeACPChild) async -> Void = { child in
            guard permissionEmitted.withLock({ $0 }) else {
                return
            }
            // Wait for the concurrent reply before fake child termination rejects writes.
            _ = await Self.waitUntilCondition(timeout: .seconds(2)) {
                child.sentFrames.contains(expectedDenial)
            }
        }

        let factory = FakeACPChildFactory { (spawnIndex: Int) -> FakeACPChild in
            FakeACPChild(
                beforeTerminate: spawnIndex == 0 ? waitForDenial : nil,
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-\(spawnIndex)") {
                        return
                    }
                    guard case .request(_, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    if spawnIndex == 0 {
                        permissionEmitted.withLock { $0 = true }
                    }
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess-\(spawnIndex)\"}}\n"
                    )
                }
            )
        }

        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())
        let stream: AsyncStream<ACPStatus> = await client.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream)

        let (_, request) = sampleNotesAndRequest()
        do {
            _ = try await client.match(request)
            XCTFail("Expected protocolFailure on permission request")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        let firstChild: FakeACPChild = try XCTUnwrap(factory.children.first)
        let sentDenial = await Self.waitUntilCondition(timeout: .seconds(2)) {
            firstChild.sentFrames.contains(expectedDenial)
        }
        XCTAssertTrue(sentDenial, "Expected permission denial response for id 77")

        await client.stop(generation: 2)
    }

    func testLoggedOutOfflineAndQuotaStatusesPreserved() async {
        let (_, request) = sampleNotesAndRequest()

        // Logged out -> .loggedOut, match -> .unavailable
        let loggedOutFactory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if case .request(let id, let method, _) = frame, method == "initialize" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}\n")
                }
            }
        }
        let loggedOutClient = ACPClient(childFactory: loggedOutFactory, configuration: fastTestConfig())
        let s1 = await loggedOutClient.start(generation: 1, cliPath: nil)
        let s1Seen = await waitForStatus(.loggedOut, in: s1)
        XCTAssertEqual(s1Seen.last, .loggedOut)
        do {
            _ = try await loggedOutClient.match(request)
            XCTFail("Expected unavailable")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .unavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        await loggedOutClient.stop(generation: 2)

        // Quota exceeded -> .quota, match -> .quotaExceeded
        let quotaFactory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if case .request(let id, let method, _) = frame, method == "initialize" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"error\":{\"code\":429,\"message\":\"Quota exceeded\"}}\n")
                }
            }
        }
        let quotaClient = ACPClient(childFactory: quotaFactory, configuration: fastTestConfig())
        let s2 = await quotaClient.start(generation: 1, cliPath: nil)
        let s2Seen = await waitForStatus(.quota, in: s2)
        XCTAssertEqual(s2Seen.last, .quota)
        do {
            _ = try await quotaClient.match(request)
            XCTFail("Expected quotaExceeded")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .quotaExceeded)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        await quotaClient.stop(generation: 2)

        // Offline -> .offline, match -> .offline
        let offlineFactory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if case .request(let id, let method, _) = frame, method == "initialize" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"error\":{\"code\":-32603,\"message\":\"dial tcp: no such host\"}}\n")
                }
            }
        }
        let offlineClient = ACPClient(
            childFactory: offlineFactory,
            configuration: fastTestConfig(backoffNS: [500_000_000], maxFailures: 1)
        )
        let s3 = await offlineClient.start(generation: 1, cliPath: nil)
        let s3Seen = await waitForStatus(.offline, in: s3)
        XCTAssertEqual(s3Seen.last, .offline)
        do {
            _ = try await offlineClient.match(request)
            XCTFail("Expected offline")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .offline)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        await offlineClient.stop(generation: 2)
    }

    // MARK: - M1, M2, M3, M4 & QA Regression Tests

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var hasEntered = false

        func waitUntilEntered() async {
            await withCheckedContinuation { cont in
                let already: Bool = lock.withLock {
                    if hasEntered { return true }
                    enteredWaiters.append(cont)
                    return false
                }
                if already { cont.resume() }
            }
        }

        func enterAndAwaitRelease() async {
            let enterConts: [CheckedContinuation<Void, Never>] = lock.withLock {
                hasEntered = true
                let list = enteredWaiters
                enteredWaiters.removeAll()
                return list
            }
            for cont in enterConts { cont.resume() }

            await withCheckedContinuation { cont in
                let alreadyOpen: Bool = lock.withLock {
                    if opened { return true }
                    releaseWaiters.append(cont)
                    return false
                }
                if alreadyOpen { cont.resume() }
            }
        }

        func open() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                opened = true
                let list = releaseWaiters
                releaseWaiters.removeAll()
                return list
            }
            for cont in waiters { cont.resume() }
        }
    }

    func testM1FencedUnsentPromptDuringPausedEncodingAndQueuedWriteProducesZeroWritesAndNoLeak() async throws {
        // 1. Pause encoding -> cancel -> release -> assert zero prompt/cancel writes and zero leaked finishedTurnResults.
        let encodeGate = AsyncGate()
        let factory1 = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m1-enc") {
                    return
                }
                if case .request(let id, let method, _) = frame, method == "session/prompt" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m1-enc\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let useGate = LockedBox(true)
        let client1 = ACPClient(
            childFactory: factory1,
            configuration: fastTestConfig(),
            encodePrompt: { id, sessionID, text in
                let shouldPause = useGate.withLock { flag -> Bool in
                    let current = flag
                    flag = false
                    return current
                }
                if shouldPause {
                    await encodeGate.enterAndAwaitRelease()
                }
                return try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
            }
        )

        let stream1 = await client1.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream1)

        let (_, request) = sampleNotesAndRequest()
        let pausedTask = Task { try await client1.match(request) }
        await encodeGate.waitUntilEntered()
        pausedTask.cancel()
        encodeGate.open()

        do {
            _ = try await pausedTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        let child1 = try XCTUnwrap(factory1.children.first)
        let postHandshakeFrames1 = child1.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        }
        XCTAssertTrue(postHandshakeFrames1.isEmpty, "Invalidated prompt during encoding must emit zero writes")
        let leakedCount1 = await client1.finishedTurnResultCount
        XCTAssertEqual(leakedCount1, 0, "Pre-waiter cancellation must not leak finishedTurnResults")

        // Session remained immediately reusable on the same incarnation.
        let followUp1 = try await client1.match(request)
        XCTAssertEqual(followUp1.matchedID.rawValue, "n001")
        await client1.stop(generation: 2)

        // 2. Queue write in child before final dispatch fence -> cancel -> release -> assert zero writes.
        let writeGate = AsyncGate()
        let pausePromptWrite = LockedBox(true)
        let factory2 = FakeACPChildFactory { _ in
            FakeACPChild(
                beforeWrite: { data in
                    guard let text = String(data: data, encoding: .utf8),
                          text.contains("\"session/prompt\"") else {
                        return
                    }
                    let shouldPause = pausePromptWrite.withLock { flag -> Bool in
                        let current = flag
                        flag = false
                        return current
                    }
                    if shouldPause {
                        await writeGate.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m1-q") {
                        return
                    }
                    if case .request(let id, let method, _) = frame, method == "session/prompt" {
                        let idStr = Self.rpcIDJSON(id)
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m1-q\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.85}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let client2 = ACPClient(childFactory: factory2, configuration: fastTestConfig())
        let stream2 = await client2.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream2)

        let queuedTask = Task { try await client2.match(request) }
        await writeGate.waitUntilEntered()
        queuedTask.cancel()
        writeGate.open()

        do {
            _ = try await queuedTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        let child2 = try XCTUnwrap(factory2.children.first)
        let postHandshakeFrames2 = child2.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        }
        XCTAssertTrue(postHandshakeFrames2.isEmpty, "Queued prompt invalidated before dispatch must emit zero writes")
        let leakedCount2 = await client2.finishedTurnResultCount
        XCTAssertEqual(leakedCount2, 0)

        let followUp2 = try await client2.match(request)
        XCTAssertEqual(followUp2.matchedID.rawValue, "n003")
        await client2.stop(generation: 2)
    }

    func testM2UncorrelatedErrorDuringCancelDrainRetiresAmbiguousStream() async throws {
        let firstChildBox = LockedBox<FakeACPChild?>(nil)
        let promptDispatched = AsyncGate()

        let factory = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-\(spawnIndex)") {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                if spawnIndex == 0 {
                    firstChildBox.withLock { $0 = child }
                    promptDispatched.open()
                } else {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.94}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client = ACPClient(
            childFactory: factory,
            configuration: fastTestConfig(cancelDrainNS: 500_000_000, backoffNS: [10_000_000])
        )
        let stream = await client.start(generation: 1, cliPath: nil)
        var iterator = stream.makeAsyncIterator()
        while let st = await iterator.next() {
            if st == .ready { break }
        }

        let (_, request) = sampleNotesAndRequest()
        let turnA = Task { try await client.match(request) }
        await promptDispatched.enterAndAwaitRelease()
        try await Task.sleep(nanoseconds: 15_000_000)
        turnA.cancel()
        do {
            _ = try await turnA.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Inject an uncorrelated error (id: null) while draining cancel:
        // must retire child 0 instead of reopening sess-m2-0 for Turn B!
        let child0 = try XCTUnwrap(firstChildBox.withLock { $0 })
        child0.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"ambiguous\"}}\n")

        var recoveredReady = false
        while let st = await iterator.next() {
            if st == .ready {
                recoveredReady = true
                break
            }
        }
        XCTAssertTrue(recoveredReady)
        XCTAssertEqual(factory.spawnCount, 2)
        XCTAssertTrue(child0.isTerminated)

        // Late untagged text emitted on retired child 0 cannot affect Turn B on child 1.
        child0.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.1}\"}}}}\n"
        )
        let turnBResult = try await client.match(request)
        XCTAssertEqual(turnBResult.matchedID.rawValue, "n003")
        await client.stop(generation: 2)
    }

    func testM2PendingCancelWriteOrderingPreventsLateCancelHittingNextTurn() async throws {
        struct State {
            var child: FakeACPChild?
            var firstPromptID: ACPRPCID?
            var promptCount: Int = 0
        }
        let state = LockedBox(State())
        let prompt1Dispatched = AsyncGate()
        let cancelWritePaused = AsyncGate()

        let factory = FakeACPChildFactory { _ in
            FakeACPChild(
                beforeWrite: { data in
                    if let text = String(data: data, encoding: .utf8),
                       text.contains("\"session/cancel\"") {
                        await cancelWritePaused.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-order") {
                        return
                    }
                    guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    let count = state.withLock { s -> Int in
                        s.promptCount += 1
                        if s.promptCount == 1 {
                            s.child = child
                            s.firstPromptID = id
                        }
                        return s.promptCount
                    }
                    if count == 1 {
                        prompt1Dispatched.open()
                    } else if count == 2 {
                        let idStr = Self.rpcIDJSON(id)
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-order\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.91}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let client = ACPClient(
            childFactory: factory,
            configuration: fastTestConfig(cancelDrainNS: 1_000_000_000)
        )
        let stream = await client.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream)

        let (_, request) = sampleNotesAndRequest()
        let turnA = Task { try await client.match(request) }
        await prompt1Dispatched.enterAndAwaitRelease()
        turnA.cancel()

        // Wait until session/cancel write is paused in flight.
        await cancelWritePaused.waitUntilEntered()
        do {
            _ = try await turnA.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Now deliver Turn A's natural correlated terminal BEFORE session/cancel write completes.
        let (childOpt, firstIDOpt) = state.withLock { ($0.child, $0.firstPromptID) }
        let child = try XCTUnwrap(childOpt)
        let firstID = try XCTUnwrap(firstIDOpt)
        let firstIDStr = Self.rpcIDJSON(firstID)
        child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(firstIDStr),\"result\":{\"stopReason\":\"end_turn\"}}\n")
        try await Task.sleep(nanoseconds: 20_000_000)

        // Release pending cancel write (fenced because terminal already arrived), then Turn B succeeds cleanly!
        cancelWritePaused.open()
        try await Task.sleep(nanoseconds: 25_000_000)

        let turnBResult = try await client.match(request)
        XCTAssertEqual(turnBResult.matchedID.rawValue, "n003")

        // Verify no session/cancel was written AFTER Turn B's session/prompt.
        let frames = child.sentFrames
        let lastPromptIndex = frames.lastIndex { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            return false
        }
        let lastCancelIndex = frames.lastIndex { frame in
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        }
        if let lastCancelIndex, let lastPromptIndex {
            XCTAssertLessThan(lastCancelIndex, lastPromptIndex, "Late session/cancel must never follow Turn B prompt")
        }

        await client.stop(generation: 2)

        // Ordering B: session/cancel ALREADY passed dispatch fence (in-flight in pipe) when Turn A's
        // natural terminal arrives -> session must stay quarantined (.unavailable) until cancel write settles!
        let stateB = LockedBox(State())
        let prompt1BDispatched = AsyncGate()
        let inFlightCancelPaused = AsyncGate()

        let factoryB = FakeACPChildFactory { _ in
            FakeACPChild(
                afterDispatch: { data in
                    if let text = String(data: data, encoding: .utf8),
                       text.contains("\"session/cancel\"") {
                        await inFlightCancelPaused.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-order-b") {
                        return
                    }
                    guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    let count = stateB.withLock { s -> Int in
                        s.promptCount += 1
                        if s.promptCount == 1 {
                            s.child = child
                            s.firstPromptID = id
                        }
                        return s.promptCount
                    }
                    if count == 1 {
                        prompt1BDispatched.open()
                    } else if count == 2 {
                        let idStr = Self.rpcIDJSON(id)
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-order-b\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.93}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let clientB = ACPClient(
            childFactory: factoryB,
            configuration: fastTestConfig(cancelDrainNS: 1_000_000_000)
        )
        let streamB = await clientB.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: streamB)

        let turnAB = Task { try await clientB.match(request) }
        await prompt1BDispatched.enterAndAwaitRelease()
        turnAB.cancel()
        await inFlightCancelPaused.waitUntilEntered()
        do {
            _ = try await turnAB.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Deliver Turn A's correlated terminal while session/cancel write is still in flight.
        let (childBOpt, firstIDBOpt) = stateB.withLock { ($0.child, $0.firstPromptID) }
        let childB = try XCTUnwrap(childBOpt)
        let firstIDB = try XCTUnwrap(firstIDBOpt)
        let firstIDBStr = Self.rpcIDJSON(firstIDB)
        childB.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(firstIDBStr),\"result\":{\"stopReason\":\"end_turn\"}}\n")
        try await Task.sleep(nanoseconds: 25_000_000)

        // Session MUST still be quarantined until the in-flight cancel write settles!
        do {
            _ = try await clientB.match(request)
            XCTFail("Expected .unavailable while in-flight session/cancel has not settled")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .unavailable)
        }

        // Release in-flight cancel write -> session reopens cleanly and Turn B runs strictly AFTER cancel.
        inFlightCancelPaused.open()
        try await Task.sleep(nanoseconds: 25_000_000)

        let turnBBResult = try await clientB.match(request)
        XCTAssertEqual(turnBBResult.matchedID.rawValue, "n001")

        let framesB = childB.sentFrames
        let lastPromptIdxB = try XCTUnwrap(framesB.lastIndex { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            return false
        })
        let lastCancelIdxB = try XCTUnwrap(framesB.lastIndex { frame in
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        })
        XCTAssertLessThan(lastCancelIdxB, lastPromptIdxB)
        await clientB.stop(generation: 2)
    }

    func testM2MalformedSuccessFramesRejectedDuringHandshakeAndTurn() async throws {
        let (_, request) = sampleNotesAndRequest()

        // 1. Unsupported protocolVersion (2) fails handshake with protocolFailure.
        let badProtoFactory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if case .request(let id, let method, _) = frame, method == "initialize" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"protocolVersion\":2}}\n")
                }
            }
        }
        let badProtoClient = ACPClient(
            childFactory: badProtoFactory,
            configuration: fastTestConfig(backoffNS: [500_000_000], maxFailures: 1)
        )
        let protoStream = await badProtoClient.start(generation: 1, cliPath: nil)
        let protoSeen = await waitForStatus(.error(.protocolFailure), in: protoStream)
        XCTAssertEqual(protoSeen.last, .error(.protocolFailure))
        await badProtoClient.stop(generation: 2)

        // 2. Wrongly typed modelId in set_model fails handshake with protocolFailure.
        let badModelFactory = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                guard case .request(let id, let method, _) = frame else { return }
                let idStr = Self.rpcIDJSON(id)
                switch method {
                case "initialize":
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"protocolVersion\":1}}\n")
                case "session/new":
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"sessionId\":\"s1\"}}\n")
                case "session/set_model":
                    child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"modelId\":123}}\n")
                default:
                    break
                }
            }
        }
        let badModelClient = ACPClient(
            childFactory: badModelFactory,
            configuration: fastTestConfig(backoffNS: [500_000_000], maxFailures: 1)
        )
        let modelStream = await badModelClient.start(generation: 1, cliPath: nil)
        let modelSeen = await waitForStatus(.error(.protocolFailure), in: modelStream)
        XCTAssertEqual(modelSeen.last, .error(.protocolFailure))
        await badModelClient.stop(generation: 2)

        // 3. Turn with missing stopReason fails with protocolFailure; non-string sessionId fails & retires child.
        let promptStep = LockedBox(0)
        let badTurnFactory = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-bad-\(spawnIndex)") {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                let idx = promptStep.withLock { count -> Int in
                    count += 1
                    return count
                }
                let idStr = Self.rpcIDJSON(id)
                if idx == 1 {
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-bad-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{}}\n"
                    )
                } else {
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":123,\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n"
                    )
                }
            }
        }
        let badTurnClient = ACPClient(
            childFactory: badTurnFactory,
            configuration: fastTestConfig(backoffNS: [500_000_000], maxFailures: 1)
        )
        let turnStream = await badTurnClient.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: turnStream)

        do {
            _ = try await badTurnClient.match(request)
            XCTFail("Expected protocolFailure for missing stopReason")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        do {
            _ = try await badTurnClient.match(request)
            XCTFail("Expected protocolFailure for non-string sessionId")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertTrue(badTurnFactory.children[0].isTerminated)
        await badTurnClient.stop(generation: 2)
    }

    func testM3DelayedInitializeStopImmediateStartAndReversedDeliveryReachesReadyOnFreshSession() async throws {
        struct InitState {
            var child0: FakeACPChild?
            var init0ID: ACPRPCID?
        }
        let initState = LockedBox(InitState())
        let init0Received = AsyncGate()

        let factory = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if spawnIndex == 0 {
                    if case .request(let id, let method, _) = frame, method == "initialize" {
                        initState.withLock {
                            $0.child0 = child
                            $0.init0ID = id
                        }
                        init0Received.open()
                    }
                    return
                }
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-fresh-\(spawnIndex)") {
                    return
                }
                if case .request(let id, let method, _) = frame, method == "session/prompt" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-fresh-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.96}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client = ACPClient(childFactory: factory, configuration: fastTestConfig())

        // Start generation 1 (initialize stays pending on child 0).
        _ = await client.start(generation: 1, cliPath: nil)
        await init0Received.enterAndAwaitRelease()

        // Reversed command delivery: Start(gen 3) reaches ACPClient BEFORE delayed Stop(gen 2)!
        let stream3 = await client.start(generation: 3, cliPath: nil)
        await client.stop(generation: 2)

        // Release child 0's delayed initialize reply after gen 3 replaced it.
        let (child0Opt, init0IDOpt) = initState.withLock { ($0.child0, $0.init0ID) }
        if let child0 = child0Opt, let init0ID = init0IDOpt {
            let idStr = Self.rpcIDJSON(init0ID)
            child0.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"protocolVersion\":1}}\n")
        }

        let seen3 = await waitForStatus(.ready, in: stream3)
        XCTAssertEqual(seen3.last, .ready)
        XCTAssertEqual(factory.spawnCount, 2)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(factory.children[0].isTerminated)

        let (_, request) = sampleNotesAndRequest()
        let selection = try await client.match(request)
        XCTAssertEqual(selection.matchedID.rawValue, "n001")

        await client.stop(generation: 4)
    }

    func testM4BlockedStdinWriterRealProcessRestartAndQuitCompletesBoundedWithNoSurvivingProcessOrCWD() async throws {
        // Build a real local fake CLI script that completes handshake and then stops reading stdin forever.
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-fake-acp-\(UUID().uuidString).sh")
        let script = """
        #!/bin/sh
        extract_id() {
            printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
        }
        IFS= read -r line1
        id1=$(extract_id "$line1")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
        IFS= read -r line2
        id2=$(extract_id "$line2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-real-%s"}}\\n' "$id2" "$$"
        IFS= read -r line3
        id3=$(extract_id "$line3")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"
        exec sleep 60
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        final class RecordingLiveFactory: ACPChildFactory, @unchecked Sendable {
            private let inner = LiveACPChildFactory()
            private let lock = NSLock()
            private var spawnedPIDs: [Int32] = []
            private var spawnedCWDs: [String] = []

            var pids: [Int32] { lock.withLock { spawnedPIDs } }
            var cwds: [String] { lock.withLock { spawnedCWDs } }

            func resolveExecutable(preferredPath: String?) -> String? {
                inner.resolveExecutable(preferredPath: preferredPath)
            }

            func spawn(executablePath: String) throws -> ACPChildSpawnResult {
                let result = try inner.spawn(executablePath: executablePath)
                lock.withLock {
                    if let live = result.child as? LiveACPChild {
                        spawnedPIDs.append(live.processIdentifier)
                    }
                    spawnedCWDs.append(result.workingDirectoryPath)
                }
                return result
            }
        }

        let factory = RecordingLiveFactory()
        let client = ACPClient(
            childFactory: factory,
            configuration: fastTestConfig(cancelDrainNS: 200_000_000, handshakeNS: 5_000_000_000)
        )

        let stream1 = await client.start(generation: 1, cliPath: scriptURL.path)
        let seen1 = await waitForStatus(.ready, in: stream1)
        XCTAssertEqual(seen1.last, .ready)

        // Send a large prompt (> 180 KB, exceeding OS pipe buffer) so the writer blocks against the unread pipe.
        let (_, baseRequest) = sampleNotesAndRequest()
        let largeTranscript = String(repeating: "A", count: 180_000)
        let largeRequest = MatchRequest(transcript: largeTranscript, questions: baseRequest.questions)
        let blockedMatchTask = Task { try await client.match(largeRequest) }

        try await Task.sleep(nanoseconds: 100_000_000)

        // Restart while child 0's writer is blocked, then immediately stop (quit).
        let startQuit = ContinuousClock().now
        _ = await client.restart(generation: 2, cliPath: scriptURL.path)
        try await Task.sleep(nanoseconds: 100_000_000)
        await client.stop(generation: 3)
        let elapsed = startQuit.duration(to: ContinuousClock().now)

        _ = try? await blockedMatchTask.value

        XCTAssertLessThan(elapsed, .seconds(5), "Restart + quit must complete within bounded time despite blocked stdin")
        let remainingRetiring = await client.activeRetiringChildCount
        XCTAssertEqual(remainingRetiring, 0)

        // Verify NO surviving child process and NO surviving private cwd directory.
        XCTAssertFalse(factory.pids.isEmpty)
        for pid in factory.pids where pid > 0 {
            #if canImport(Darwin) || canImport(Glibc)
            let alive = kill(pid, 0) == 0
            XCTAssertFalse(alive, "Child process \(pid) survived shutdown")
            #endif
        }
        for cwd in factory.cwds {
            XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "Temp cwd \(cwd) survived shutdown")
        }
    }

    func testM1CoordinatorExpiryGuardFencesPausedEncodeAndQueuedWriteWithoutCancellation() async throws {
        // 1. Paused encoding expires via coordinator-supplied guard WITHOUT Task cancellation -> zero writes.
        let encodeGate = AsyncGate()
        let allowed1 = LockedBox(true)
        let pauseEncodeOnce = LockedBox(true)
        let factory1 = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m1-exp-enc") {
                    return
                }
                if case .request(let id, let method, _) = frame, method == "session/prompt" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m1-exp-enc\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client1 = ACPClient(
            childFactory: factory1,
            configuration: fastTestConfig(),
            encodePrompt: { id, sessionID, text in
                let shouldPause = pauseEncodeOnce.withLock { flag -> Bool in
                    let current = flag
                    flag = false
                    return current
                }
                if shouldPause {
                    await encodeGate.enterAndAwaitRelease()
                }
                return try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
            }
        )
        let stream1 = await client1.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream1)

        let (_, request) = sampleNotesAndRequest()
        let task1 = Task {
            try await client1.match(request, canDispatch: { allowed1.withLock { $0 } })
        }
        await encodeGate.waitUntilEntered()
        // Deadline D passes while sleeper has NOT cancelled task1.
        allowed1.withLock { $0 = false }
        encodeGate.open()

        do {
            _ = try await task1.value
            XCTFail("Expected MatchTransportError.timeout")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .timeout)
        }

        let child1 = try XCTUnwrap(factory1.children.first)
        let postHandshake1 = child1.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        }
        XCTAssertTrue(postHandshake1.isEmpty, "Expired prompt during encode must emit zero writes")
        let leaked1 = await client1.finishedTurnResultCount
        XCTAssertEqual(leaked1, 0)

        let followUp1 = try await client1.match(request)
        XCTAssertEqual(followUp1.matchedID.rawValue, "n001")
        XCTAssertEqual(factory1.spawnCount, 1)
        await client1.stop(generation: 2)

        // 2. Queued write held past D WITHOUT Task cancellation -> fenced at final dispatch, zero writes.
        let writeGate = AsyncGate()
        let allowed2 = LockedBox(true)
        let pauseWriteOnce = LockedBox(true)
        let factory2 = FakeACPChildFactory { _ in
            FakeACPChild(
                beforeWrite: { data in
                    guard let text = String(data: data, encoding: .utf8),
                          text.contains("\"session/prompt\"") else {
                        return
                    }
                    let shouldPause = pauseWriteOnce.withLock { flag -> Bool in
                        let current = flag
                        flag = false
                        return current
                    }
                    if shouldPause {
                        await writeGate.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m1-exp-q") {
                        return
                    }
                    if case .request(let id, let method, _) = frame, method == "session/prompt" {
                        let idStr = Self.rpcIDJSON(id)
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m1-exp-q\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.88}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let client2 = ACPClient(childFactory: factory2, configuration: fastTestConfig())
        let stream2 = await client2.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream2)

        let task2 = Task {
            try await client2.match(request, canDispatch: { allowed2.withLock { $0 } })
        }
        await writeGate.waitUntilEntered()
        // Deadline D expires while writer is held and task2 is NOT cancelled.
        allowed2.withLock { $0 = false }
        writeGate.open()

        do {
            _ = try await task2.value
            XCTFail("Expected MatchTransportError.timeout")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .timeout)
        }

        let child2 = try XCTUnwrap(factory2.children.first)
        let postHandshake2 = child2.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            if case .notification(let method, _) = frame { return method == "session/cancel" }
            return false
        }
        XCTAssertTrue(postHandshake2.isEmpty, "Expired queued prompt must emit zero writes without cancellation")
        let leaked2 = await client2.finishedTurnResultCount
        XCTAssertEqual(leaked2, 0)

        let followUp2 = try await client2.match(request)
        XCTAssertEqual(followUp2.matchedID.rawValue, "n003")
        XCTAssertEqual(factory2.spawnCount, 1)
        await client2.stop(generation: 2)
    }

    func testM2AmbiguousUntaggedOutputBeforeBDispatchRejectedOnSameChild() async throws {
        let (_, request) = sampleNotesAndRequest()

        // 1. Same child: Turn A completes, Turn B pauses in beforeWrite; late untagged chunk from A arrives
        // BEFORE B dispatches. Must reject B with protocolFailure (not win on empty-text end_turn) and retire child 0.
        let turnBWritePaused = AsyncGate()
        let promptCounter = LockedBox(0)
        let factory1 = FakeACPChildFactory { spawnIndex in
            FakeACPChild(
                beforeWrite: { data in
                    guard spawnIndex == 0,
                          let text = String(data: data, encoding: .utf8),
                          text.contains("\"session/prompt\"") else {
                        return
                    }
                    let count = promptCounter.withLock { n -> Int in
                        n += 1
                        return n
                    }
                    if count == 2 {
                        await turnBWritePaused.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-same-\(spawnIndex)") {
                        return
                    }
                    guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    let idStr = Self.rpcIDJSON(id)
                    if spawnIndex == 0 {
                        let count = promptCounter.withLock { $0 }
                        if count == 1 {
                            child.emitStdout(
                                "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-same-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.92}\"}}}}\n" +
                                "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                            )
                        } else {
                            // If Turn B had mistakenly dispatched, an empty-text end_turn would let A's chunk win!
                            child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n")
                        }
                    } else {
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-same-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.96}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let client1 = ACPClient(
            childFactory: factory1,
            configuration: fastTestConfig(backoffNS: [10_000_000])
        )
        let stream1 = await client1.start(generation: 1, cliPath: nil)
        var iter1 = stream1.makeAsyncIterator()
        while let st = await iter1.next() {
            if st == .ready { break }
        }

        // Turn A succeeds on child 0.
        let turnA = try await client1.match(request)
        XCTAssertEqual(turnA.matchedID.rawValue, "n001")
        XCTAssertEqual(factory1.spawnCount, 1)

        // Turn B starts on the SAME child 0 and pauses before dispatch.
        let turnBTask = Task { try await client1.match(request) }
        await turnBWritePaused.waitUntilEntered()
        XCTAssertEqual(factory1.spawnCount, 1)

        // Inject late untagged agent_message_chunk from Turn A while Turn B's write is paused.
        let child0 = try XCTUnwrap(factory1.children.first)
        child0.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-same-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.95}\"}}}}\n"
        )
        try await Task.sleep(nanoseconds: 20_000_000)
        turnBWritePaused.open()

        do {
            _ = try await turnBTask.value
            XCTFail("Expected protocolFailure when ambiguous untagged output arrives before B dispatch")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        let child0PromptWrites = child0.sentFrames.filter { frame in
            if case .request(_, let method, _) = frame { return method == "session/prompt" }
            return false
        }
        XCTAssertEqual(child0PromptWrites.count, 1, "Turn B's prompt must be fenced before reaching child 0 stdin")

        var recoveredReady = false
        while let st = await iter1.next() {
            if st == .ready {
                recoveredReady = true
                break
            }
        }
        XCTAssertTrue(recoveredReady)
        XCTAssertTrue(child0.isTerminated)
        XCTAssertEqual(factory1.spawnCount, 2)

        let turnC = try await client1.match(request)
        XCTAssertEqual(turnC.matchedID.rawValue, "n003")
        await client1.stop(generation: 2)

        // 2. Same child: late untagged chunk arrives while Turn B is paused inside encodePrompt.
        let encodeGate = AsyncGate()
        let encodeCount = LockedBox(0)
        let factory2 = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-enc-\(spawnIndex)") {
                    return
                }
                if case .request(let id, let method, _) = frame, method == "session/prompt" {
                    let idStr = Self.rpcIDJSON(id)
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-enc-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }
        let client2 = ACPClient(
            childFactory: factory2,
            configuration: fastTestConfig(backoffNS: [500_000_000], maxFailures: 1),
            encodePrompt: { id, sessionID, text in
                let idx = encodeCount.withLock { n -> Int in
                    n += 1
                    return n
                }
                if idx == 2 {
                    await encodeGate.enterAndAwaitRelease()
                }
                return try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
            }
        )
        let stream2 = await client2.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream2)

        let encTurnA = try await client2.match(request)
        XCTAssertEqual(encTurnA.matchedID.rawValue, "n001")

        let encTurnBTask = Task { try await client2.match(request) }
        await encodeGate.waitUntilEntered()
        let child2 = try XCTUnwrap(factory2.children.first)
        child2.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n"
        )
        try await Task.sleep(nanoseconds: 20_000_000)
        encodeGate.open()

        do {
            _ = try await encTurnBTask.value
            XCTFail("Expected protocolFailure when ambiguous untagged output arrives during B encoding")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }
        let leakedEnc = await client2.finishedTurnResultCount
        XCTAssertEqual(leakedEnc, 0)
        XCTAssertTrue(child2.isTerminated)
        await client2.stop(generation: 2)

        // 3. Same child: late chunk EXPLICITLY tagged with Turn A's rpcId before B dispatch is ignored,
        // allowing Turn B to dispatch and succeed on the SAME child.
        struct TaggedState {
            var promptCount = 0
            var turnARPCID: ACPRPCID?
        }
        let taggedState = LockedBox(TaggedState())
        let taggedBGate = AsyncGate()
        let factory3 = FakeACPChildFactory { _ in
            FakeACPChild(
                beforeWrite: { data in
                    guard let text = String(data: data, encoding: .utf8),
                          text.contains("\"session/prompt\"") else {
                        return
                    }
                    let count = taggedState.withLock { s -> Int in
                        s.promptCount += 1
                        return s.promptCount
                    }
                    if count == 2 {
                        await taggedBGate.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-tagged") {
                        return
                    }
                    guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    let idStr = Self.rpcIDJSON(id)
                    let count = taggedState.withLock { s -> Int in
                        if s.promptCount == 1 {
                            s.turnARPCID = id
                        }
                        return s.promptCount
                    }
                    if count == 1 {
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-tagged\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    } else {
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-tagged\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.97}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }
        let client3 = ACPClient(childFactory: factory3, configuration: fastTestConfig())
        let stream3 = await client3.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream3)

        let taggedA = try await client3.match(request)
        XCTAssertEqual(taggedA.matchedID.rawValue, "n001")
        let turnAID = try XCTUnwrap(taggedState.withLock { $0.turnARPCID })
        let turnAIDStr = Self.rpcIDJSON(turnAID)

        let taggedBTask = Task { try await client3.match(request) }
        await taggedBGate.waitUntilEntered()

        let child3 = try XCTUnwrap(factory3.children.first)
        child3.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-tagged\",\"rpcId\":\(turnAIDStr),\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.99}\"}}}}\n"
        )
        try await Task.sleep(nanoseconds: 15_000_000)
        taggedBGate.open()

        let taggedB = try await taggedBTask.value
        XCTAssertEqual(taggedB.matchedID.rawValue, "n003")
        XCTAssertEqual(factory3.spawnCount, 1)
        XCTAssertFalse(child3.isTerminated)
        await client3.stop(generation: 2)
    }

    func testM2DecoderBufferedLateUntaggedChunkBeforeBDispatchNeverReturnsATurnID() async throws {
        let (_, request) = sampleNotesAndRequest()

        // 1. Exact round-3 counterexample:
        //    Pause B's write on child 0, let the decoder buffer A's late untagged agent_message_chunk
        //    WITHOUT its newline, synchronize on buffering, release B and synchronize on B's dispatch,
        //    then send the newline and B's empty-text end_turn. B must NEVER return A's ID (n001);
        //    the client must reject with protocolFailure, retire child 0, and recover on child 1.
        let turnBWritePaused = AsyncGate()
        let promptCounter = LockedBox(0)
        let turnBRPCIDBox = LockedBox<ACPRPCID?>(nil)
        let factory1 = FakeACPChildFactory { spawnIndex in
            FakeACPChild(
                beforeWrite: { data in
                    guard spawnIndex == 0,
                          let text = String(data: data, encoding: .utf8),
                          text.contains("\"session/prompt\"") else {
                        return
                    }
                    let count = promptCounter.withLock { n -> Int in
                        n += 1
                        return n
                    }
                    if count == 2 {
                        await turnBWritePaused.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-buf-\(spawnIndex)") {
                        return
                    }
                    guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    let idStr = Self.rpcIDJSON(id)
                    if spawnIndex == 0 {
                        let count = promptCounter.withLock { $0 }
                        if count == 1 {
                            child.emitStdout(
                                "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-buf-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.92}\"}}}}\n" +
                                "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                            )
                        } else {
                            // Record B's dispatched RPC ID; test emits newline + empty-text end_turn after observing dispatch.
                            turnBRPCIDBox.withLock { $0 = id }
                        }
                    } else {
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-buf-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.96}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let client1 = ACPClient(
            childFactory: factory1,
            configuration: fastTestConfig(backoffNS: [10_000_000])
        )
        let stream1 = await client1.start(generation: 1, cliPath: nil)
        var iter1 = stream1.makeAsyncIterator()
        while let st = await iter1.next() {
            if st == .ready { break }
        }

        // Turn A succeeds with n001 on child 0.
        let turnA = try await client1.match(request)
        XCTAssertEqual(turnA.matchedID.rawValue, "n001")
        XCTAssertEqual(factory1.spawnCount, 1)

        // Start Turn B on the SAME child 0 and pause before dispatch.
        let turnBTask = Task { try await client1.match(request) }
        await turnBWritePaused.waitUntilEntered()
        XCTAssertEqual(factory1.spawnCount, 1)

        // Buffer A's late untagged agent_message_chunk WITHOUT its trailing newline.
        let child0 = try XCTUnwrap(factory1.children.first)
        let partialLateChunk = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-buf-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.98}\"}}}}"
        let expectedPartialBytes = partialLateChunk.utf8.count
        child0.emitStdout(partialLateChunk)

        let bufferedBeforeDispatch = await Self.waitUntilAsyncCondition(timeout: .seconds(2)) {
            await client1.bufferedDecoderByteCount == expectedPartialBytes
        }
        XCTAssertTrue(bufferedBeforeDispatch, "Decoder must buffer A's partial untagged chunk before B dispatches")

        // Now dispatch Turn B and wait until B's prompt has actually been written to child 0.
        turnBWritePaused.open()
        let bDispatched = await Self.waitUntilCondition(timeout: .seconds(2)) {
            turnBRPCIDBox.withLock { $0 != nil }
        }
        XCTAssertTrue(bDispatched, "Turn B must dispatch before completing the buffered frame")
        let turnBID = try XCTUnwrap(turnBRPCIDBox.withLock { $0 })
        let turnBIDStr = Self.rpcIDJSON(turnBID)

        // Complete A's buffered chunk with newline and immediately follow with B's empty-text end_turn.
        child0.emitStdout("\n{\"jsonrpc\":\"2.0\",\"id\":\(turnBIDStr),\"result\":{\"stopReason\":\"end_turn\"}}\n")

        do {
            let selection = try await turnBTask.value
            XCTFail("Turn B must never return A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        var recoveredReady = false
        while let st = await iter1.next() {
            if st == .ready {
                recoveredReady = true
                break
            }
        }
        XCTAssertTrue(recoveredReady)
        XCTAssertTrue(child0.isTerminated)
        XCTAssertEqual(factory1.spawnCount, 2)

        let turnC = try await client1.match(request)
        XCTAssertEqual(turnC.matchedID.rawValue, "n003")
        await client1.stop(generation: 2)

        // 2. Positive controls on the same child:
        //    (a) Decoder-buffered late chunk explicitly tagged with A's rpcId does NOT retire child 0.
        //    (b) Decoder-buffered lone CR ("\r") before dispatch followed by LF + B's valid chunk does NOT retire child 0.
        struct PositiveState {
            var promptCount = 0
            var turnARPCID: ACPRPCID?
            var turnBRPCID: ACPRPCID?
            var turnCRPCID: ACPRPCID?
        }
        let positiveState = LockedBox(PositiveState())
        let turnBGate = AsyncGate()
        let turnCGate = AsyncGate()
        let factory2 = FakeACPChildFactory { _ in
            FakeACPChild(
                beforeWrite: { data in
                    guard let text = String(data: data, encoding: .utf8),
                          text.contains("\"session/prompt\"") else {
                        return
                    }
                    let count = positiveState.withLock { s -> Int in
                        s.promptCount += 1
                        return s.promptCount
                    }
                    if count == 2 {
                        await turnBGate.enterAndAwaitRelease()
                    } else if count == 3 {
                        await turnCGate.enterAndAwaitRelease()
                    }
                },
                onWrite: { frame, child in
                    if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-pos") {
                        return
                    }
                    guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                        return
                    }
                    let count = positiveState.withLock { s -> Int in
                        if s.promptCount == 1 {
                            s.turnARPCID = id
                        } else if s.promptCount == 2 {
                            s.turnBRPCID = id
                        } else if s.promptCount == 3 {
                            s.turnCRPCID = id
                        }
                        return s.promptCount
                    }
                    if count == 1 {
                        let idStr = Self.rpcIDJSON(id)
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-pos\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    }
                }
            )
        }

        let client2 = ACPClient(childFactory: factory2, configuration: fastTestConfig())
        let stream2 = await client2.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream2)

        let posA = try await client2.match(request)
        XCTAssertEqual(posA.matchedID.rawValue, "n001")
        let posAID = try XCTUnwrap(positiveState.withLock { $0.turnARPCID })
        let posAIDStr = Self.rpcIDJSON(posAID)
        let child2 = try XCTUnwrap(factory2.children.first)

        // (a) Partial tagged chunk from A buffered before B dispatches.
        let posBTask = Task { try await client2.match(request) }
        await turnBGate.waitUntilEntered()

        let partialTagged = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-pos\",\"rpcId\":\(posAIDStr),\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.99}\"}}}}"
        let expectedTaggedBytes = partialTagged.utf8.count
        child2.emitStdout(partialTagged)
        let taggedBuffered = await Self.waitUntilAsyncCondition(timeout: .seconds(2)) {
            await client2.bufferedDecoderByteCount == expectedTaggedBytes
        }
        XCTAssertTrue(taggedBuffered)

        turnBGate.open()
        let posBDispatched = await Self.waitUntilCondition(timeout: .seconds(2)) {
            positiveState.withLock { $0.turnBRPCID != nil }
        }
        XCTAssertTrue(posBDispatched)
        let posBIDStr = Self.rpcIDJSON(try XCTUnwrap(positiveState.withLock { $0.turnBRPCID }))

        child2.emitStdout(
            "\n{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-pos\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.95}\"}}}}\n" +
            "{\"jsonrpc\":\"2.0\",\"id\":\(posBIDStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
        )
        let posB = try await posBTask.value
        XCTAssertEqual(posB.matchedID.rawValue, "n003")
        XCTAssertEqual(factory2.spawnCount, 1)
        XCTAssertFalse(child2.isTerminated)

        // (b) Split blank CRLF ("\r" before C dispatches, "\n" + C's response after C dispatches).
        let posCTask = Task { try await client2.match(request) }
        await turnCGate.waitUntilEntered()

        child2.emitStdout("\r")
        let crBuffered = await Self.waitUntilAsyncCondition(timeout: .seconds(2)) {
            await client2.bufferedDecoderByteCount == 1
        }
        XCTAssertTrue(crBuffered)

        turnCGate.open()
        let posCDispatched = await Self.waitUntilCondition(timeout: .seconds(2)) {
            positiveState.withLock { $0.turnCRPCID != nil }
        }
        XCTAssertTrue(posCDispatched)
        let posCIDStr = Self.rpcIDJSON(try XCTUnwrap(positiveState.withLock { $0.turnCRPCID }))

        child2.emitStdout(
            "\n{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-pos\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.94}\"}}}}\n" +
            "{\"jsonrpc\":\"2.0\",\"id\":\(posCIDStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
        )
        let posC = try await posCTask.value
        XCTAssertEqual(posC.matchedID.rawValue, "n003")
        XCTAssertEqual(factory2.spawnCount, 1)
        XCTAssertFalse(child2.isTerminated)
        await client2.stop(generation: 2)
    }

    func testM2PausedReaderQueuedUntaggedSelectionBeforeBDispatchRetiresWithoutReturningATurnID() async throws {
        let (_, request) = sampleNotesAndRequest()

        // 1. Exact round-4 counterexample on one child:
        //    Pause the reader after Turn A completes, enqueue A's complete untagged selection
        //    into AsyncStream BEFORE Turn B dispatches, dispatch Turn B (emitting B's empty-text
        //    end_turn behind A's queued stdout), then resume the reader.
        //    Stdout must be tagged at capture before enqueueing so Turn B retires child 0 with
        //    protocolFailure and NEVER publishes A's ID (n001) for B.
        let readerPaused1 = AsyncGate()
        let pauseNextStdout1 = LockedBox(false)
        let promptCounter1 = LockedBox(0)
        let turnBRPCID1 = LockedBox<ACPRPCID?>(nil)
        let factory1 = FakeACPChildFactory { spawnIndex in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-r4-\(spawnIndex)") {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                let idStr = Self.rpcIDJSON(id)
                if spawnIndex == 0 {
                    let count = promptCounter1.withLock { n -> Int in
                        n += 1
                        return n
                    }
                    if count == 1 {
                        child.emitStdout(
                            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.92}\"}}}}\n" +
                            "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                        )
                    } else {
                        turnBRPCID1.withLock { $0 = id }
                        // Empty-text end_turn for B queued AFTER B dispatches.
                        child.emitStdout("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n")
                    }
                } else {
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-\(spawnIndex)\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.96}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client1 = ACPClient(
            childFactory: factory1,
            configuration: fastTestConfig(backoffNS: [10_000_000]),
            beforeHandleChildEvent: { event in
                guard case .stdout = event else { return }
                let shouldPause = pauseNextStdout1.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldPause {
                    await readerPaused1.enterAndAwaitRelease()
                }
            }
        )

        let stream1 = await client1.start(generation: 1, cliPath: nil)
        var iter1 = stream1.makeAsyncIterator()
        while let st = await iter1.next() {
            if st == .ready { break }
        }

        let turnA1 = try await client1.match(request)
        XCTAssertEqual(turnA1.matchedID.rawValue, "n001")
        XCTAssertEqual(factory1.spawnCount, 1)

        // Pause the reader task on a benign heartbeat so subsequent stdout remains queued in AsyncStream.
        let child0 = try XCTUnwrap(factory1.children.first)
        pauseNextStdout1.withLock { $0 = true }
        child0.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-0\",\"update\":{\"sessionUpdate\":\"heartbeat\"}}}\n"
        )
        await readerPaused1.waitUntilEntered()

        // Queue A's late untagged selection in AsyncStream while reader is paused and BEFORE B dispatches.
        child0.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-0\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.99}\"}}}}\n"
        )

        // Dispatch Turn B on the independent write path while reader is still paused.
        let turnBTask1 = Task { try await client1.match(request) }
        let bDispatched1 = await Self.waitUntilCondition(timeout: .seconds(2)) {
            turnBRPCID1.withLock { $0 != nil }
        }
        XCTAssertTrue(bDispatched1, "Turn B must dispatch before resuming the paused reader")

        // Resume the reader; A's queued untagged chunk must be rejected via its capture-time epoch.
        readerPaused1.open()

        do {
            let selection = try await turnBTask1.value
            XCTFail("Turn B must never publish A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        var recoveredReady1 = false
        while let st = await iter1.next() {
            if st == .ready {
                recoveredReady1 = true
                break
            }
        }
        XCTAssertTrue(recoveredReady1)
        XCTAssertTrue(child0.isTerminated)
        XCTAssertEqual(factory1.spawnCount, 2)

        let turnC1 = try await client1.match(request)
        XCTAssertEqual(turnC1.matchedID.rawValue, "n003")
        await client1.stop(generation: 2)

        // 2. Positive control with paused reader:
        //    A late chunk explicitly tagged with A's rpcId queued in AsyncStream before B dispatches
        //    is ignored after reader resumes, and B succeeds with n003 on the SAME child.
        struct TaggedPausedState {
            var promptCount = 0
            var turnARPCID: ACPRPCID?
            var turnBRPCID: ACPRPCID?
        }
        let taggedState = LockedBox(TaggedPausedState())
        let readerPaused2 = AsyncGate()
        let pauseNextStdout2 = LockedBox(false)
        let factory2 = FakeACPChildFactory { _ in
            FakeACPChild { frame, child in
                if Self.handleStandardHandshake(frame, on: child, sessionID: "sess-m2-r4-tag") {
                    return
                }
                guard case .request(let id, let method, _) = frame, method == "session/prompt" else {
                    return
                }
                let idStr = Self.rpcIDJSON(id)
                let count = taggedState.withLock { s -> Int in
                    s.promptCount += 1
                    if s.promptCount == 1 {
                        s.turnARPCID = id
                    } else if s.promptCount == 2 {
                        s.turnBRPCID = id
                    }
                    return s.promptCount
                }
                if count == 1 {
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-tag\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.9}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                } else {
                    child.emitStdout(
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-tag\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n003\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.97}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    )
                }
            }
        }

        let client2 = ACPClient(
            childFactory: factory2,
            configuration: fastTestConfig(),
            beforeHandleChildEvent: { event in
                guard case .stdout = event else { return }
                let shouldPause = pauseNextStdout2.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldPause {
                    await readerPaused2.enterAndAwaitRelease()
                }
            }
        )
        let stream2 = await client2.start(generation: 1, cliPath: nil)
        _ = await waitForStatus(.ready, in: stream2)

        let turnA2 = try await client2.match(request)
        XCTAssertEqual(turnA2.matchedID.rawValue, "n001")
        let turnAID2Str = Self.rpcIDJSON(try XCTUnwrap(taggedState.withLock { $0.turnARPCID }))
        let child2 = try XCTUnwrap(factory2.children.first)

        pauseNextStdout2.withLock { $0 = true }
        child2.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-tag\",\"update\":{\"sessionUpdate\":\"heartbeat\"}}}\n"
        )
        await readerPaused2.waitUntilEntered()

        child2.emitStdout(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-m2-r4-tag\",\"rpcId\":\(turnAID2Str),\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.99}\"}}}}\n"
        )

        let turnBTask2 = Task { try await client2.match(request) }
        let bDispatched2 = await Self.waitUntilCondition(timeout: .seconds(2)) {
            taggedState.withLock { $0.turnBRPCID != nil }
        }
        XCTAssertTrue(bDispatched2)

        readerPaused2.open()
        let turnB2 = try await turnBTask2.value
        XCTAssertEqual(turnB2.matchedID.rawValue, "n003")
        XCTAssertEqual(factory2.spawnCount, 1)
        XCTAssertFalse(child2.isTerminated)
        await client2.stop(generation: 2)

        // 3. Real LiveACPChild pipe + stdinQueue ordering test:
        //    Real child 0 completes Turn A, emits a late untagged n001 chunk into its stdout pipe
        //    (captured & tagged by LiveACPChild before AsyncStream enqueue), reader pauses before
        //    handleChildEvent, Turn B dispatches on LiveACPChild's independent stdinQueue (replying
        //    with empty-text end_turn), then reader resumes. Must retire child 0 without publishing
        //    A's ID for B and recover on real child 1.
        let triggerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r4-trigger-\(UUID().uuidString)")
        let script0URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r4-child0-\(UUID().uuidString).sh")
        let script1URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r4-child1-\(UUID().uuidString).sh")
        defer {
            try? FileManager.default.removeItem(at: triggerURL)
            try? FileManager.default.removeItem(at: script0URL)
            try? FileManager.default.removeItem(at: script1URL)
        }

        let script0 = """
        #!/bin/sh
        extract_id() {
            printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
        }
        IFS= read -r line1
        id1=$(extract_id "$line1")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
        IFS= read -r line2
        id2=$(extract_id "$line2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-live-r4-0"}}\\n' "$id2"
        IFS= read -r line3
        id3=$(extract_id "$line3")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

        IFS= read -r p1
        pid1=$(extract_id "$p1")
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r4-0","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

        while [ ! -f "\(triggerURL.path)" ]; do
            sleep 0.01
        done
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r4-0","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n'

        IFS= read -r p2
        pid2=$(extract_id "$p2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
        exec sleep 60
        """

        let script1 = """
        #!/bin/sh
        extract_id() {
            printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
        }
        IFS= read -r line1
        id1=$(extract_id "$line1")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
        IFS= read -r line2
        id2=$(extract_id "$line2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-live-r4-1"}}\\n' "$id2"
        IFS= read -r line3
        id3=$(extract_id "$line3")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

        IFS= read -r p1
        pid1=$(extract_id "$p1")
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r4-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.96}"}}}}\\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"
        exec sleep 60
        """

        try script0.write(to: script0URL, atomically: true, encoding: .utf8)
        try script1.write(to: script1URL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script1URL.path)

        final class TwoScriptLiveFactory: ACPChildFactory, @unchecked Sendable {
            private let inner = LiveACPChildFactory()
            private let lock = NSLock()
            private let script0Path: String
            private let script1Path: String
            private var spawns = 0
            private var firstClock: ACPDispatchClock?

            init(script0Path: String, script1Path: String) {
                self.script0Path = script0Path
                self.script1Path = script1Path
            }

            var spawnCount: Int { lock.withLock { spawns } }
            var child0Clock: ACPDispatchClock? { lock.withLock { firstClock } }

            func resolveExecutable(preferredPath: String?) -> String? {
                preferredPath ?? script0Path
            }

            func spawn(executablePath: String) throws -> ACPChildSpawnResult {
                let index = lock.withLock { () -> Int in
                    let current = spawns
                    spawns += 1
                    return current
                }
                let path = index == 0 ? script0Path : script1Path
                let result = try inner.spawn(executablePath: path)
                if index == 0 {
                    lock.withLock {
                        firstClock = result.child.dispatchClock
                    }
                }
                return result
            }
        }

        let liveFactory = TwoScriptLiveFactory(script0Path: script0URL.path, script1Path: script1URL.path)
        let liveReaderPaused = AsyncGate()
        let livePauseNextStdout = LockedBox(false)
        let liveClient = ACPClient(
            childFactory: liveFactory,
            configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000]),
            beforeHandleChildEvent: { event in
                guard case .stdout = event else { return }
                let shouldPause = livePauseNextStdout.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldPause {
                    await liveReaderPaused.enterAndAwaitRelease()
                }
            }
        )

        let liveStream = await liveClient.start(generation: 1, cliPath: script0URL.path)
        var liveIter = liveStream.makeAsyncIterator()
        while let st = await liveIter.next() {
            if st == .ready { break }
        }

        let liveTurnA = try await liveClient.match(request)
        XCTAssertEqual(liveTurnA.matchedID.rawValue, "n001")
        XCTAssertEqual(liveFactory.spawnCount, 1)
        let liveClock0 = try XCTUnwrap(liveFactory.child0Clock)
        XCTAssertEqual(liveClock0.currentEpoch(), 1)

        // Trigger real child 0 to write A's late untagged chunk and pause the reader before handleChildEvent.
        livePauseNextStdout.withLock { $0 = true }
        try Data("go".utf8).write(to: triggerURL)
        await liveReaderPaused.waitUntilEntered()

        // Dispatch Turn B on LiveACPChild's independent stdinQueue while reader is paused.
        let liveTurnBTask = Task { try await liveClient.match(request) }
        let liveBDispatched = await Self.waitUntilCondition(timeout: .seconds(2)) {
            liveClock0.currentEpoch() >= 2
        }
        XCTAssertTrue(liveBDispatched, "Turn B must acquire dispatch on LiveACPChild stdinQueue before resuming reader")

        // Resume reader; LiveACPChild's capture-time tag (< 2) must retire child 0 without returning n001.
        liveReaderPaused.open()

        do {
            let selection = try await liveTurnBTask.value
            XCTFail("Live Turn B must never publish A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        var liveRecoveredReady = false
        while let st = await liveIter.next() {
            if st == .ready {
                liveRecoveredReady = true
                break
            }
        }
        XCTAssertTrue(liveRecoveredReady)
        XCTAssertEqual(liveFactory.spawnCount, 2)

        let liveTurnC = try await liveClient.match(request)
        XCTAssertEqual(liveTurnC.matchedID.rawValue, "n003")
        await liveClient.stop(generation: 2)
    }

    func testM2ReadableStdoutBeforeBWithDelayedCaptureNeverReturnsATurnID() async throws {
        let (_, request) = sampleNotesAndRequest()

        // 1. Exact round-5 counterexample on a real LiveACPChild pipe:
        //    Turn A completes on real child 0; child 0 writes A's late untagged selection (n001)
        //    to its stdout pipe; readabilityHandler fires (confirming pipe readability BEFORE B)
        //    and blocks in beforeStdoutCapture BEFORE capture/epoch-sampling; Turn B dispatches
        //    on the independent stdinQueue (child 0 replies with empty-text end_turn only);
        //    then delayed capture is released.
        //    Serialized nonblocking pre-dispatch drain must capture A's readable bytes under
        //    prior epoch 1 before advancing to epoch 2, retiring child 0 with protocolFailure
        //    so B NEVER returns A's ID (n001).
        let triggerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r5-trigger-\(UUID().uuidString)")
        let script0URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r5-child0-\(UUID().uuidString).sh")
        let script1URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r5-child1-\(UUID().uuidString).sh")
        defer {
            try? FileManager.default.removeItem(at: triggerURL)
            try? FileManager.default.removeItem(at: script0URL)
            try? FileManager.default.removeItem(at: script1URL)
        }

        let script0 = """
        #!/bin/sh
        extract_id() {
            printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
        }
        IFS= read -r line1
        id1=$(extract_id "$line1")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
        IFS= read -r line2
        id2=$(extract_id "$line2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-live-r5-0"}}\\n' "$id2"
        IFS= read -r line3
        id3=$(extract_id "$line3")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

        IFS= read -r p1
        pid1=$(extract_id "$p1")
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r5-0","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

        while [ ! -f "\(triggerURL.path)" ]; do
            sleep 0.01
        done
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r5-0","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n'

        IFS= read -r p2
        pid2=$(extract_id "$p2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
        exec sleep 60
        """

        let script1 = """
        #!/bin/sh
        extract_id() {
            printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
        }
        IFS= read -r line1
        id1=$(extract_id "$line1")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
        IFS= read -r line2
        id2=$(extract_id "$line2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-live-r5-1"}}\\n' "$id2"
        IFS= read -r line3
        id3=$(extract_id "$line3")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

        IFS= read -r p1
        pid1=$(extract_id "$p1")
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r5-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.96}"}}}}\\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"
        exec sleep 60
        """

        try script0.write(to: script0URL, atomically: true, encoding: .utf8)
        try script1.write(to: script1URL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script1URL.path)

        final class DelayedCaptureLiveFactory: ACPChildFactory, @unchecked Sendable {
            private let lock = NSLock()
            private let script0Path: String
            private let script1Path: String
            private let child0BeforeCapture: @Sendable () -> Void
            private var spawns = 0
            private var firstClock: ACPDispatchClock?

            init(
                script0Path: String,
                script1Path: String,
                child0BeforeCapture: @escaping @Sendable () -> Void
            ) {
                self.script0Path = script0Path
                self.script1Path = script1Path
                self.child0BeforeCapture = child0BeforeCapture
            }

            var spawnCount: Int { lock.withLock { spawns } }
            var child0Clock: ACPDispatchClock? { lock.withLock { firstClock } }

            func resolveExecutable(preferredPath: String?) -> String? {
                preferredPath ?? script0Path
            }

            func spawn(executablePath: String) throws -> ACPChildSpawnResult {
                let index = lock.withLock { () -> Int in
                    let current = spawns
                    spawns += 1
                    return current
                }
                let path = index == 0 ? script0Path : script1Path
                let factory = LiveACPChildFactory(
                    beforeStdoutCapture: index == 0 ? child0BeforeCapture : nil
                )
                let result = try factory.spawn(executablePath: path)
                if index == 0 {
                    lock.withLock {
                        firstClock = result.child.dispatchClock
                    }
                }
                return result
            }
        }

        let delayNextCapture = LockedBox(false)
        let readabilityConfirmed = LockedBox(false)
        let captureReleased = LockedBox(false)
        let releaseCaptureSemaphore = DispatchSemaphore(value: 0)
        defer { releaseCaptureSemaphore.signal() }

        let factory1 = DelayedCaptureLiveFactory(
            script0Path: script0URL.path,
            script1Path: script1URL.path,
            child0BeforeCapture: {
                let shouldDelay = delayNextCapture.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldDelay {
                    readabilityConfirmed.withLock { $0 = true }
                    _ = releaseCaptureSemaphore.wait(timeout: .now() + .seconds(5))
                    captureReleased.withLock { $0 = true }
                }
            }
        )

        let client1 = ACPClient(
            childFactory: factory1,
            configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000])
        )
        let stream1 = await client1.start(generation: 1, cliPath: script0URL.path)
        var iter1 = stream1.makeAsyncIterator()
        while let st = await iter1.next() {
            if st == .ready { break }
        }

        let turnA1 = try await client1.match(request)
        XCTAssertEqual(turnA1.matchedID.rawValue, "n001")
        XCTAssertEqual(factory1.spawnCount, 1)
        let clock0 = try XCTUnwrap(factory1.child0Clock)
        XCTAssertEqual(clock0.currentEpoch(), 1)

        // Arm delayed capture BEFORE triggering child 0's late untagged selection.
        delayNextCapture.withLock { $0 = true }
        try Data("go".utf8).write(to: triggerURL)

        let readableBeforeB = await Self.waitUntilCondition(timeout: .seconds(2)) {
            readabilityConfirmed.withLock { $0 }
        }
        XCTAssertTrue(readableBeforeB, "Child 0 stdout readability must be confirmed before Turn B starts")
        XCTAssertFalse(captureReleased.withLock { $0 }, "Capture must still be delayed until after B dispatch attempt")

        // Dispatch Turn B while readabilityHandler is still blocked before capture.
        let turnBTask1 = Task { try await client1.match(request) }
        let bDispatched1 = await Self.waitUntilCondition(timeout: .seconds(2)) {
            clock0.currentEpoch() >= 2
        }
        XCTAssertTrue(bDispatched1, "Turn B dispatch attempt must run while capture is delayed")

        // Release delayed capture AFTER the dispatch attempt.
        releaseCaptureSemaphore.signal()

        do {
            let selection = try await turnBTask1.value
            XCTFail("Turn B must never return A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
        } catch let error as MatchTransportError {
            XCTAssertEqual(error, .protocolFailure)
        }

        var recoveredReady1 = false
        while let st = await iter1.next() {
            if st == .ready {
                recoveredReady1 = true
                break
            }
        }
        XCTAssertTrue(recoveredReady1)
        XCTAssertEqual(factory1.spawnCount, 2)

        let turnC1 = try await client1.match(request)
        XCTAssertEqual(turnC1.matchedID.rawValue, "n003")
        await client1.stop(generation: 2)

        // 2. Positive control on a real LiveACPChild pipe:
        //    Same readability-confirmed-before-B + delayed-capture interleaving, but A's late chunk
        //    is explicitly tagged with A's rpcId. Nonblocking pre-dispatch drain tags it with epoch 1,
        //    ACPClient ignores the tagged old chunk, and Turn B succeeds with n003 on the SAME child.
        let trigger2URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r5-trigger2-\(UUID().uuidString)")
        let taggedScriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r5-tagged-\(UUID().uuidString).sh")
        defer {
            try? FileManager.default.removeItem(at: trigger2URL)
            try? FileManager.default.removeItem(at: taggedScriptURL)
        }

        let taggedScript = """
        #!/bin/sh
        extract_id() {
            printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
        }
        IFS= read -r line1
        id1=$(extract_id "$line1")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
        IFS= read -r line2
        id2=$(extract_id "$line2")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-live-r5-tag"}}\\n' "$id2"
        IFS= read -r line3
        id3=$(extract_id "$line3")
        printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

        IFS= read -r p1
        pid1=$(extract_id "$p1")
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r5-tag","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

        while [ ! -f "\(trigger2URL.path)" ]; do
            sleep 0.01
        done
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r5-tag","rpcId":%s,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n' "$pid1"

        IFS= read -r p2
        pid2=$(extract_id "$p2")
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-live-r5-tag","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.97}"}}}}\\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
        exec sleep 60
        """
        try taggedScript.write(to: taggedScriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: taggedScriptURL.path)

        let delayNextCapture2 = LockedBox(false)
        let readabilityConfirmed2 = LockedBox(false)
        let releaseCaptureSemaphore2 = DispatchSemaphore(value: 0)
        defer { releaseCaptureSemaphore2.signal() }

        let factory2 = DelayedCaptureLiveFactory(
            script0Path: taggedScriptURL.path,
            script1Path: script1URL.path,
            child0BeforeCapture: {
                let shouldDelay = delayNextCapture2.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldDelay {
                    readabilityConfirmed2.withLock { $0 = true }
                    _ = releaseCaptureSemaphore2.wait(timeout: .now() + .seconds(5))
                }
            }
        )

        let client2 = ACPClient(
            childFactory: factory2,
            configuration: fastTestConfig(handshakeNS: 2_000_000_000)
        )
        let stream2 = await client2.start(generation: 1, cliPath: taggedScriptURL.path)
        _ = await waitForStatus(.ready, in: stream2)

        let turnA2 = try await client2.match(request)
        XCTAssertEqual(turnA2.matchedID.rawValue, "n001")
        let clock2 = try XCTUnwrap(factory2.child0Clock)

        delayNextCapture2.withLock { $0 = true }
        try Data("go".utf8).write(to: trigger2URL)

        let readable2 = await Self.waitUntilCondition(timeout: .seconds(2)) {
            readabilityConfirmed2.withLock { $0 }
        }
        XCTAssertTrue(readable2)

        let turnBTask2 = Task { try await client2.match(request) }
        let bDispatched2 = await Self.waitUntilCondition(timeout: .seconds(2)) {
            clock2.currentEpoch() >= 2
        }
        XCTAssertTrue(bDispatched2)

        releaseCaptureSemaphore2.signal()

        let turnB2 = try await turnBTask2.value
        XCTAssertEqual(turnB2.matchedID.rawValue, "n003")
        XCTAssertEqual(factory2.spawnCount, 1)
        await client2.stop(generation: 2)
    }

    func testM2FinalDispatchGuardAndPreStdinWriteAmbiguousOutputRetiresAndRecovers() async throws {
        let (_, request) = sampleNotesAndRequest()

        final class GuardRaceLiveFactory: ACPChildFactory, @unchecked Sendable {
            private let lock = NSLock()
            private let script0Path: String
            private let script1Path: String
            private let child0BeforeCapture: (@Sendable () -> Void)?
            private let child0BeforeStdinWrite: (@Sendable () -> Void)?
            private var spawns = 0
            private var firstClock: ACPDispatchClock?

            init(
                script0Path: String,
                script1Path: String,
                child0BeforeCapture: (@Sendable () -> Void)? = nil,
                child0BeforeStdinWrite: (@Sendable () -> Void)? = nil
            ) {
                self.script0Path = script0Path
                self.script1Path = script1Path
                self.child0BeforeCapture = child0BeforeCapture
                self.child0BeforeStdinWrite = child0BeforeStdinWrite
            }

            var spawnCount: Int { lock.withLock { spawns } }
            var child0Clock: ACPDispatchClock? { lock.withLock { firstClock } }

            func resolveExecutable(preferredPath: String?) -> String? {
                preferredPath ?? script0Path
            }

            func spawn(executablePath: String) throws -> ACPChildSpawnResult {
                let index = lock.withLock { () -> Int in
                    let current = spawns
                    spawns += 1
                    return current
                }
                let path = index == 0 ? script0Path : script1Path
                let factory = LiveACPChildFactory(
                    beforeStdoutCapture: index == 0 ? child0BeforeCapture : nil,
                    beforeStdinWrite: index == 0 ? child0BeforeStdinWrite : nil
                )
                let result = try factory.spawn(executablePath: path)
                if index == 0 {
                    lock.withLock {
                        firstClock = result.child.dispatchClock
                    }
                }
                return result
            }
        }

        func makeUntaggedChild0Script(sessionID: String, triggerPath: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

            while [ ! -f "\(triggerPath)" ]; do
                sleep 0.01
            done
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n'

            IFS= read -r p2
            pid2=$(extract_id "$p2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
            exec sleep 60
            """
        }

        func makeRecoveryChild1Script(sessionID: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.96}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"
            exec sleep 60
            """
        }

        func makeTaggedChild0Script(sessionID: String, triggerPath: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

            while [ ! -f "\(triggerPath)" ]; do
                sleep 0.01
            done
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","rpcId":%s,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n' "$pid1"

            IFS= read -r p2
            pid2=$(extract_id "$p2")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.97}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
            exec sleep 60
            """
        }

        let script1URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r6-child1-\(UUID().uuidString).sh")
        try makeRecoveryChild1Script(sessionID: "sess-live-r6-1").write(to: script1URL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script1URL.path)
        defer { try? FileManager.default.removeItem(at: script1URL) }

        // 1A. Round-6 closure test (delayed capture):
        //     Final dispatch guard (`canDispatch()` on stdinQueue) triggers A's late untagged write
        //     and waits for confirmed pipe readability (with readabilityHandler blocked before capture)
        //     before returning `true`. Post-guard pre-write drain must capture A under prior epoch 1
        //     before writing B and advancing to epoch 2 -> B rejects with protocolFailure and recovers.
        do {
            let triggerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1a-trigger-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1a-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: triggerURL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makeUntaggedChild0Script(sessionID: "sess-live-r6-1a", triggerPath: triggerURL.path)
                .write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let releaseCaptureSem = DispatchSemaphore(value: 0)
            defer { releaseCaptureSem.signal() }

            let factory = GuardRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldBlock = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldBlock {
                        readabilitySem.signal()
                        _ = releaseCaptureSem.wait(timeout: .now() + .seconds(5))
                    }
                }
            )

            let postEncodeGuardCalls = LockedBox<Int?>(nil)
            let finalGuardConfirmedReadability = LockedBox(false)
            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000]),
                encodePrompt: { id, sessionID, text in
                    let data = try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
                    postEncodeGuardCalls.withLock { count in
                        if count != nil { count = 0 }
                    }
                    return data
                }
            )

            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            var iter = stream.makeAsyncIterator()
            while let st = await iter.next() {
                if st == .ready { break }
            }

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)
            XCTAssertEqual(clock0.currentEpoch(), 1)

            postEncodeGuardCalls.withLock { $0 = -1 }
            let turnBTask = Task {
                try await client.match(request, canDispatch: {
                    let isFinalGuard = postEncodeGuardCalls.withLock { count -> Bool in
                        guard let current = count, current >= 0 else { return false }
                        count = current + 1
                        return current == 1
                    }
                    if isFinalGuard {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: triggerURL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        finalGuardConfirmedReadability.withLock { $0 = confirmed }
                    }
                    return true
                })
            }

            let bCommitted = await Self.waitUntilCondition(timeout: .seconds(3)) {
                clock0.currentEpoch() >= 2
            }
            XCTAssertTrue(bCommitted, "Turn B write must complete while readabilityHandler is held")
            releaseCaptureSem.signal()

            do {
                let selection = try await turnBTask.value
                XCTFail("Turn B must never publish A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
            XCTAssertTrue(finalGuardConfirmedReadability.withLock { $0 }, "Final dispatch guard must confirm readability before returning true")

            var recoveredReady = false
            while let st = await iter.next() {
                if st == .ready {
                    recoveredReady = true
                    break
                }
            }
            XCTAssertTrue(recoveredReady)
            XCTAssertEqual(factory.spawnCount, 2)

            let turnC = try await client.match(request)
            XCTAssertEqual(turnC.matchedID.rawValue, "n003")
            await client.stop(generation: 2)
        }

        // 1B. Round-6 closure test (unpaused live readabilityHandler):
        //     Final dispatch guard triggers A's late untagged write and waits for confirmed
        //     readability without blocking readabilityHandler, then returns `true`.
        do {
            let triggerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1b-trigger-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1b-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: triggerURL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makeUntaggedChild0Script(sessionID: "sess-live-r6-1b", triggerPath: triggerURL.path)
                .write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)

            let factory = GuardRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldSignal = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldSignal {
                        readabilitySem.signal()
                    }
                }
            )

            let postEncodeGuardCalls = LockedBox<Int?>(nil)
            let finalGuardConfirmedReadability = LockedBox(false)
            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000]),
                encodePrompt: { id, sessionID, text in
                    let data = try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
                    postEncodeGuardCalls.withLock { count in
                        if count != nil { count = 0 }
                    }
                    return data
                }
            )

            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            var iter = stream.makeAsyncIterator()
            while let st = await iter.next() {
                if st == .ready { break }
            }

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")

            postEncodeGuardCalls.withLock { $0 = -1 }
            do {
                let selection = try await client.match(request, canDispatch: {
                    let isFinalGuard = postEncodeGuardCalls.withLock { count -> Bool in
                        guard let current = count, current >= 0 else { return false }
                        count = current + 1
                        return current == 1
                    }
                    if isFinalGuard {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: triggerURL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        finalGuardConfirmedReadability.withLock { $0 = confirmed }
                    }
                    return true
                })
                XCTFail("Turn B must never publish A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
            XCTAssertTrue(finalGuardConfirmedReadability.withLock { $0 })

            var recoveredReady = false
            while let st = await iter.next() {
                if st == .ready {
                    recoveredReady = true
                    break
                }
            }
            XCTAssertTrue(recoveredReady)
            XCTAssertEqual(factory.spawnCount, 2)

            let turnC = try await client.match(request)
            XCTAssertEqual(turnC.matchedID.rawValue, "n003")
            await client.stop(generation: 2)
        }

        // 1C. Post-guard / pre-stdin-write interval test:
        //     `canDispatch()` returns `true` while pipe is empty, then A's late untagged selection
        //     becomes readable AFTER `canDispatch()` returned and BEFORE `write(stdinFD)` runs.
        //     `writeAllInterruptibleOrdered` keeps the epoch at 1 until the final stdin write and
        //     drains A under epoch 1 -> B rejects with protocolFailure and recovers on child 1.
        do {
            let triggerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1c-trigger-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1c-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: triggerURL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makeUntaggedChild0Script(sessionID: "sess-live-r6-1c", triggerPath: triggerURL.path)
                .write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armBeforeStdinWrite = LockedBox(false)
            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let releaseCaptureSem = DispatchSemaphore(value: 0)
            let preWriteConfirmed = LockedBox(false)
            defer { releaseCaptureSem.signal() }

            let factory = GuardRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldBlock = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldBlock {
                        readabilitySem.signal()
                        _ = releaseCaptureSem.wait(timeout: .now() + .seconds(5))
                    }
                },
                child0BeforeStdinWrite: {
                    let shouldTrigger = armBeforeStdinWrite.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldTrigger {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: triggerURL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        preWriteConfirmed.withLock { $0 = confirmed }
                    }
                }
            )

            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000])
            )
            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            var iter = stream.makeAsyncIterator()
            while let st = await iter.next() {
                if st == .ready { break }
            }

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)
            XCTAssertEqual(clock0.currentEpoch(), 1)

            armBeforeStdinWrite.withLock { $0 = true }
            let turnBTask = Task { try await client.match(request) }
            let bCommitted = await Self.waitUntilCondition(timeout: .seconds(3)) {
                clock0.currentEpoch() >= 2
            }
            XCTAssertTrue(bCommitted)
            releaseCaptureSem.signal()

            do {
                let selection = try await turnBTask.value
                XCTFail("Turn B must never publish A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
            XCTAssertTrue(preWriteConfirmed.withLock { $0 })

            var recoveredReady = false
            while let st = await iter.next() {
                if st == .ready {
                    recoveredReady = true
                    break
                }
            }
            XCTAssertTrue(recoveredReady)
            XCTAssertEqual(factory.spawnCount, 2)

            let turnC = try await client.match(request)
            XCTAssertEqual(turnC.matchedID.rawValue, "n003")
            await client.stop(generation: 2)
        }

        // 1D. Positive control:
        //     Final dispatch guard triggers A's late chunk EXPLICITLY TAGGED with A's rpcId and
        //     waits for confirmed readability (with delayed capture) before returning `true`.
        //     Pre-write drain tags it with epoch 1, ACPClient ignores the tagged old chunk, and
        //     Turn B succeeds with n003 on the SAME child.
        do {
            let triggerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1d-trigger-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r6-1d-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: triggerURL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makeTaggedChild0Script(sessionID: "sess-live-r6-1d", triggerPath: triggerURL.path)
                .write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let releaseCaptureSem = DispatchSemaphore(value: 0)
            defer { releaseCaptureSem.signal() }

            let factory = GuardRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldBlock = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldBlock {
                        readabilitySem.signal()
                        _ = releaseCaptureSem.wait(timeout: .now() + .seconds(5))
                    }
                }
            )

            let postEncodeGuardCalls = LockedBox<Int?>(nil)
            let finalGuardConfirmedReadability = LockedBox(false)
            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000),
                encodePrompt: { id, sessionID, text in
                    let data = try ACPFrameEncoder.encodeSessionPrompt(id: id, sessionID: sessionID, text: text)
                    postEncodeGuardCalls.withLock { count in
                        if count != nil { count = 0 }
                    }
                    return data
                }
            )

            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            _ = await waitForStatus(.ready, in: stream)

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)

            postEncodeGuardCalls.withLock { $0 = -1 }
            let turnBTask = Task {
                try await client.match(request, canDispatch: {
                    let isFinalGuard = postEncodeGuardCalls.withLock { count -> Bool in
                        guard let current = count, current >= 0 else { return false }
                        count = current + 1
                        return current == 1
                    }
                    if isFinalGuard {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: triggerURL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        finalGuardConfirmedReadability.withLock { $0 = confirmed }
                    }
                    return true
                })
            }

            let bCommitted = await Self.waitUntilCondition(timeout: .seconds(3)) {
                clock0.currentEpoch() >= 2
            }
            XCTAssertTrue(bCommitted)
            releaseCaptureSem.signal()

            let turnB = try await turnBTask.value
            XCTAssertEqual(turnB.matchedID.rawValue, "n003")
            XCTAssertTrue(finalGuardConfirmedReadability.withLock { $0 })
            XCTAssertEqual(factory.spawnCount, 1)
            await client.stop(generation: 2)
        }
    }

    func testM2DrainToWriteGapAndPostWriteDrainTradeoff() async throws {
        let (_, request) = sampleNotesAndRequest()

        final class GapRaceLiveFactory: ACPChildFactory, @unchecked Sendable {
            private let lock = NSLock()
            private let script0Path: String
            private let script1Path: String
            private let child0BeforeCapture: (@Sendable () -> Void)?
            private let child0BeforeStdinWriteSyscall: (@Sendable () -> Void)?
            private let child0AfterFinalStdinWrite: (@Sendable () -> Void)?
            private var spawns = 0
            private var firstClock: ACPDispatchClock?

            init(
                script0Path: String,
                script1Path: String,
                child0BeforeCapture: (@Sendable () -> Void)? = nil,
                child0BeforeStdinWriteSyscall: (@Sendable () -> Void)? = nil,
                child0AfterFinalStdinWrite: (@Sendable () -> Void)? = nil
            ) {
                self.script0Path = script0Path
                self.script1Path = script1Path
                self.child0BeforeCapture = child0BeforeCapture
                self.child0BeforeStdinWriteSyscall = child0BeforeStdinWriteSyscall
                self.child0AfterFinalStdinWrite = child0AfterFinalStdinWrite
            }

            var spawnCount: Int { lock.withLock { spawns } }
            var child0Clock: ACPDispatchClock? { lock.withLock { firstClock } }

            func resolveExecutable(preferredPath: String?) -> String? {
                preferredPath ?? script0Path
            }

            func spawn(executablePath: String) throws -> ACPChildSpawnResult {
                let index = lock.withLock { () -> Int in
                    let current = spawns
                    spawns += 1
                    return current
                }
                let path = index == 0 ? script0Path : script1Path
                let factory = LiveACPChildFactory(
                    beforeStdoutCapture: index == 0 ? child0BeforeCapture : nil,
                    beforeStdinWriteSyscall: index == 0 ? child0BeforeStdinWriteSyscall : nil,
                    afterFinalStdinWrite: index == 0 ? child0AfterFinalStdinWrite : nil
                )
                let result = try factory.spawn(executablePath: path)
                if index == 0 {
                    lock.withLock {
                        firstClock = result.child.dispatchClock
                    }
                }
                return result
            }
        }

        func makeRecoveryChild1Script(sessionID: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.96}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"
            exec sleep 60
            """
        }

        func makeFullUntaggedGapScript(sessionID: String, triggerPath: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

            while [ ! -f "\(triggerPath)" ]; do
                sleep 0.01
            done
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n'

            IFS= read -r p2
            pid2=$(extract_id "$p2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
            exec sleep 60
            """
        }

        func makePartialUntaggedGapScript(sessionID: String, trigger1Path: String, trigger2Path: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

            while [ ! -f "\(trigger1Path)" ]; do
                sleep 0.01
            done
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk",'

            IFS= read -r p2
            pid2=$(extract_id "$p2")
            while [ ! -f "\(trigger2Path)" ]; do
                sleep 0.01
            done
            printf '"content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
            exec sleep 60
            """
        }

        func makeImmediateUntaggedBScript(sessionID: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

            IFS= read -r p2
            pid2=$(extract_id "$p2")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.97}"}}}}\\n{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
            exec sleep 60
            """
        }

        func makeTaggedGapScript(sessionID: String, trigger1Path: String, trigger2Path: String) -> String {
            """
            #!/bin/sh
            extract_id() {
                printf '%s' "$1" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p'
            }
            IFS= read -r line1
            id1=$(extract_id "$line1")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id1"
            IFS= read -r line2
            id2=$(extract_id "$line2")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"\(sessionID)"}}\\n' "$id2"
            IFS= read -r line3
            id3=$(extract_id "$line3")
            printf '{"jsonrpc":"2.0","id":%s,"result":{"modelId":"gemini-helium-medium"}}\\n' "$id3"

            IFS= read -r p1
            pid1=$(extract_id "$p1")
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.92}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid1"

            while [ ! -f "\(trigger1Path)" ]; do
                sleep 0.01
            done
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","rpcId":%s,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n001\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.99}"}}}}\\n' "$pid1"

            IFS= read -r p2
            pid2=$(extract_id "$p2")
            while [ ! -f "\(trigger2Path)" ]; do
                sleep 0.01
            done
            printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\(sessionID)","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"{\\\\"matched_id\\\\":\\\\"n003\\\\",\\\\"alternatives\\\\":[],\\\\"confidence\\\\":0.97}"}}}}\\n'
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$pid2"
            exec sleep 60
            """
        }

        let script1URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("inh-m2-r7-child1-\(UUID().uuidString).sh")
        try makeRecoveryChild1Script(sessionID: "sess-live-r7-1").write(to: script1URL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script1URL.path)
        defer { try? FileManager.default.removeItem(at: script1URL) }

        // 2A. Round-7 closure test (full untagged frame in drain-to-write gap):
        //     Triggers A's late untagged n001 AFTER pre-write drain returned EAGAIN and BEFORE
        //     the stdin write syscall while `ioOrderLock` blocks `handleStdoutReadable()`.
        //     Confirms pipe readability there, then requires post-write drain at prior epoch 1
        //     before epoch 2 commit -> B rejects with protocolFailure and recovers on child 1.
        do {
            let triggerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2a-trigger-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2a-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: triggerURL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makeFullUntaggedGapScript(sessionID: "sess-live-r7-2a", triggerPath: triggerURL.path)
                .write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armBeforeSyscall = LockedBox(false)
            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let gapReadabilityConfirmed = LockedBox(false)

            let factory = GapRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldSignal = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldSignal {
                        readabilitySem.signal()
                    }
                },
                child0BeforeStdinWriteSyscall: {
                    let shouldTrigger = armBeforeSyscall.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldTrigger {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: triggerURL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        gapReadabilityConfirmed.withLock { $0 = confirmed }
                    }
                }
            )

            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000])
            )
            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            var iter = stream.makeAsyncIterator()
            while let st = await iter.next() {
                if st == .ready { break }
            }

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)
            XCTAssertEqual(clock0.currentEpoch(), 1)

            armBeforeSyscall.withLock { $0 = true }
            do {
                let selection = try await client.match(request)
                XCTFail("Turn B must never publish A's ID (\(selection.matchedID.rawValue)); expected protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
            XCTAssertTrue(
                gapReadabilityConfirmed.withLock { $0 },
                "Must confirm A's stdout readability between final pre-write drain and stdin write syscall"
            )

            var recoveredReady = false
            while let st = await iter.next() {
                if st == .ready {
                    recoveredReady = true
                    break
                }
            }
            XCTAssertTrue(recoveredReady)
            XCTAssertEqual(factory.spawnCount, 2)

            let turnC = try await client.match(request)
            XCTAssertEqual(turnC.matchedID.rawValue, "n003")
            await client.stop(generation: 2)
        }

        // 2B. Round-7 partial-frame closure test:
        //     A's partial untagged frame (no LF) arrives between pre-write drain and stdin write
        //     syscall (confirmed readable there) and is drained by post-write drain at epoch 1.
        //     Its completion LF + B's textless end_turn arrive strictly AFTER epoch 2 commits.
        //     Prior epoch 1 must be preserved across the partial frame -> retire + recover.
        do {
            let trigger1URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2b-t1-\(UUID().uuidString)")
            let trigger2URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2b-t2-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2b-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: trigger1URL)
                try? FileManager.default.removeItem(at: trigger2URL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makePartialUntaggedGapScript(
                sessionID: "sess-live-r7-2b",
                trigger1Path: trigger1URL.path,
                trigger2Path: trigger2URL.path
            ).write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armBeforeSyscall = LockedBox(false)
            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let gapReadabilityConfirmed = LockedBox(false)

            let factory = GapRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldSignal = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldSignal {
                        readabilitySem.signal()
                    }
                },
                child0BeforeStdinWriteSyscall: {
                    let shouldTrigger = armBeforeSyscall.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldTrigger {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: trigger1URL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        gapReadabilityConfirmed.withLock { $0 = confirmed }
                    }
                }
            )

            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000])
            )
            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            var iter = stream.makeAsyncIterator()
            while let st = await iter.next() {
                if st == .ready { break }
            }

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)
            XCTAssertEqual(clock0.currentEpoch(), 1)

            armBeforeSyscall.withLock { $0 = true }
            let turnBTask = Task { try await client.match(request) }

            let bCommittedBeforeSuffix = await Self.waitUntilCondition(timeout: .seconds(3)) {
                clock0.currentEpoch() >= 2
            }
            XCTAssertTrue(bCommittedBeforeSuffix, "Epoch 2 must commit after draining partial prefix at epoch 1")
            try Data("go".utf8).write(to: trigger2URL)

            do {
                let selection = try await turnBTask.value
                XCTFail("Turn B must never publish A's partial-frame ID (\(selection.matchedID.rawValue)); expected protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
            XCTAssertTrue(
                gapReadabilityConfirmed.withLock { $0 },
                "Must confirm A's partial-frame stdout readability between pre-write drain and stdin write syscall"
            )

            var recoveredReady = false
            while let st = await iter.next() {
                if st == .ready {
                    recoveredReady = true
                    break
                }
            }
            XCTAssertTrue(recoveredReady)
            XCTAssertEqual(factory.spawnCount, 2)

            let turnC = try await client.match(request)
            XCTAssertEqual(turnC.matchedID.rawValue, "n003")
            await client.stop(generation: 2)
        }

        // 2C. Immediate untagged B reply tradeoff test:
        //     No late A output exists. Child 0 replies immediately to B's prompt with B's own
        //     untagged n003 chunk + end_turn BEFORE the post-write drain executes.
        //     The conservative post-write drain stamps those bytes at prior epoch 1, rejecting B
        //     with protocolFailure, retiring child 0, and recovering cleanly on child 1.
        do {
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2c-child0-\(UUID().uuidString).sh")
            defer { try? FileManager.default.removeItem(at: script0URL) }
            try makeImmediateUntaggedBScript(sessionID: "sess-live-r7-2c")
                .write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armBeforeSyscall = LockedBox(false)
            let armAfterFinalWrite = LockedBox(false)
            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let immediateBReplyConfirmed = LockedBox(false)

            let factory = GapRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldSignal = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldSignal {
                        readabilitySem.signal()
                    }
                },
                child0BeforeStdinWriteSyscall: {
                    let shouldArm = armBeforeSyscall.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldArm {
                        armCapture.withLock { $0 = true }
                    }
                },
                child0AfterFinalStdinWrite: {
                    let shouldWait = armAfterFinalWrite.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldWait {
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        immediateBReplyConfirmed.withLock { $0 = confirmed }
                    }
                }
            )

            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000, backoffNS: [20_000_000])
            )
            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            var iter = stream.makeAsyncIterator()
            while let st = await iter.next() {
                if st == .ready { break }
            }

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)
            XCTAssertEqual(clock0.currentEpoch(), 1)

            armBeforeSyscall.withLock { $0 = true }
            armAfterFinalWrite.withLock { $0 = true }
            do {
                let selection = try await client.match(request)
                XCTFail("Conservative post-write drain should reject immediate untagged B reply (\(selection.matchedID.rawValue)) with protocolFailure")
            } catch let error as MatchTransportError {
                XCTAssertEqual(error, .protocolFailure)
            }
            XCTAssertTrue(
                immediateBReplyConfirmed.withLock { $0 },
                "Must confirm B's immediate untagged reply became readable before post-write drain"
            )

            var recoveredReady = false
            while let st = await iter.next() {
                if st == .ready {
                    recoveredReady = true
                    break
                }
            }
            XCTAssertTrue(recoveredReady)
            XCTAssertEqual(factory.spawnCount, 2)

            let turnC = try await client.match(request)
            XCTAssertEqual(turnC.matchedID.rawValue, "n003")
            await client.stop(generation: 2)
        }

        // 2D. Positive control in drain-to-write gap:
        //     A's late chunk EXPLICITLY TAGGED with A's rpcId arrives between pre-write drain and
        //     stdin write syscall (confirmed readable there). Post-write drain stamps it at epoch 1;
        //     ACPClient ignores the tagged old chunk and B's post-commit untagged reply succeeds
        //     with n003 on the SAME child.
        do {
            let trigger1URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2d-t1-\(UUID().uuidString)")
            let trigger2URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2d-t2-\(UUID().uuidString)")
            let script0URL = FileManager.default.temporaryDirectory
                .appendingPathComponent("inh-m2-r7-2d-child0-\(UUID().uuidString).sh")
            defer {
                try? FileManager.default.removeItem(at: trigger1URL)
                try? FileManager.default.removeItem(at: trigger2URL)
                try? FileManager.default.removeItem(at: script0URL)
            }
            try makeTaggedGapScript(
                sessionID: "sess-live-r7-2d",
                trigger1Path: trigger1URL.path,
                trigger2Path: trigger2URL.path
            ).write(to: script0URL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script0URL.path)

            let armBeforeSyscall = LockedBox(false)
            let armCapture = LockedBox(false)
            let readabilitySem = DispatchSemaphore(value: 0)
            let gapReadabilityConfirmed = LockedBox(false)

            let factory = GapRaceLiveFactory(
                script0Path: script0URL.path,
                script1Path: script1URL.path,
                child0BeforeCapture: {
                    let shouldSignal = armCapture.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldSignal {
                        readabilitySem.signal()
                    }
                },
                child0BeforeStdinWriteSyscall: {
                    let shouldTrigger = armBeforeSyscall.withLock { flag -> Bool in
                        guard flag else { return false }
                        flag = false
                        return true
                    }
                    if shouldTrigger {
                        armCapture.withLock { $0 = true }
                        try? Data("go".utf8).write(to: trigger1URL)
                        let confirmed = readabilitySem.wait(timeout: .now() + .seconds(2)) == .success
                        gapReadabilityConfirmed.withLock { $0 = confirmed }
                    }
                }
            )

            let client = ACPClient(
                childFactory: factory,
                configuration: fastTestConfig(handshakeNS: 2_000_000_000)
            )
            let stream = await client.start(generation: 1, cliPath: script0URL.path)
            _ = await waitForStatus(.ready, in: stream)

            let turnA = try await client.match(request)
            XCTAssertEqual(turnA.matchedID.rawValue, "n001")
            let clock0 = try XCTUnwrap(factory.child0Clock)
            XCTAssertEqual(clock0.currentEpoch(), 1)

            armBeforeSyscall.withLock { $0 = true }
            let turnBTask = Task { try await client.match(request) }

            let bCommitted = await Self.waitUntilCondition(timeout: .seconds(3)) {
                clock0.currentEpoch() >= 2
            }
            XCTAssertTrue(bCommitted)
            try Data("go".utf8).write(to: trigger2URL)

            let turnB = try await turnBTask.value
            XCTAssertEqual(turnB.matchedID.rawValue, "n003")
            XCTAssertTrue(gapReadabilityConfirmed.withLock { $0 })
            XCTAssertEqual(factory.spawnCount, 1)
            await client.stop(generation: 2)
        }
    }
}
