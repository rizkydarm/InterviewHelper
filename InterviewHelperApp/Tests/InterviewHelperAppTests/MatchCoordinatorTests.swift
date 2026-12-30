import Foundation
import XCTest
import NoteCore
@testable import InterviewHelperApp

final class MatchCoordinatorTests: XCTestCase {
    // MARK: - Fictional Test Fixtures

    private static let revision1Markdown = """
    ## 月面図書館での工夫
    Q: 月面図書館ではどんな工夫をしましたか？
    Keywords: 返却箱, 色分け, 月面図書館
    - 無重力でも本が飛び出さないように…
    - 返却先が一目で分かるように…
    ---
    返却箱に柔らかいふたを付け、棚ごとに色分けしました。

    ## 軌道植物園の自動化
    Keywords: 水分センサー, 定期通知, 軌道植物園
    - 乾燥に早く気づける仕組みを…
    ---
    鉢ごとに水分センサーを配置しました。

    ## 銀河郵便の配達改善
    Q: 配達ミスを減らすために何を取り組みましたか？
    Keywords: 二重確認, 仕分け表, 配達ミス
    - 出発前に星域コードを声出し確認して…

    ## 砂漠天文台の夜間当番
    Q: 砂嵐の日に機材をどう守りましたか？
    Keywords: 防塵カバー, 予備電源, 砂嵐
    - 観測開始前に防塵カバーの密着を確認して…
    - 停電に備えて予備電源の残量を記録して…
    ---
    防塵カバーを二重にし、予備電源の残量を翌朝へ引き継ぎました。
    """

    private static let revision2Markdown = """
    ## 海底農場の水温管理
    Q: 海底農場の水温はどう保ちましたか？
    Keywords: 水温計, 循環ポンプ, 海底農場
    - 潮流の変化に合わせて循環量を調整して…
    ---
    水温計の記録をもとに循環ポンプの流量を段階的に切り替えました。
    """

    // MARK: - Deterministic Test Doubles

    private final class CallOrderLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func record(_ entry: String) {
            lock.lock()
            entries.append(entry)
            lock.unlock()
        }

        var snapshot: [String] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    private final class ControlledMatchClock: MatchClock, @unchecked Sendable {
        private struct Sleeper {
            let id: UInt64
            let deadline: ContinuousClock.Instant
            let continuation: CheckedContinuation<Void, Error>
        }

        private let lock = NSLock()
        private var current: ContinuousClock.Instant
        private var nextSleeperID: UInt64 = 0
        private var sleepers: [Sleeper] = []

        init(start: ContinuousClock.Instant = ContinuousClock().now) {
            self.current = start
        }

        var now: ContinuousClock.Instant {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        var activeSleeperCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return sleepers.count
        }

        func set(_ instant: ContinuousClock.Instant) {
            lock.lock()
            current = instant
            lock.unlock()
        }

        func advance(by duration: Duration) {
            lock.lock()
            current = current.advanced(by: duration)
            lock.unlock()
        }

        func wakeDueSleepers() {
            let due: [CheckedContinuation<Void, Error>] = lock.withLock {
                let now = current
                var ready: [CheckedContinuation<Void, Error>] = []
                var remaining: [Sleeper] = []
                for sleeper in sleepers {
                    if sleeper.deadline <= now {
                        ready.append(sleeper.continuation)
                    } else {
                        remaining.append(sleeper)
                    }
                }
                sleepers = remaining
                return ready
            }
            for continuation in due {
                continuation.resume()
            }
        }

        func wakeAllSleepers() {
            let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
                let list = sleepers.map(\.continuation)
                sleepers.removeAll()
                return list
            }
            for continuation in pending {
                continuation.resume()
            }
        }

        func sleep(until deadline: ContinuousClock.Instant) async throws {
            let sleeperID: UInt64 = lock.withLock {
                nextSleeperID &+= 1
                return nextSleeperID
            }

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    var immediateResult: Result<Void, Error>?
                    lock.withLock {
                        if Task.isCancelled {
                            immediateResult = .failure(CancellationError())
                        } else if current >= deadline {
                            immediateResult = .success(())
                        } else {
                            sleepers.append(
                                Sleeper(id: sleeperID, deadline: deadline, continuation: continuation)
                            )
                        }
                    }
                    if let immediateResult {
                        continuation.resume(with: immediateResult)
                    }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    guard let index = self.sleepers.firstIndex(where: { $0.id == sleeperID }) else {
                        return nil
                    }
                    return self.sleepers.remove(at: index).continuation
                }
                cancelled?.resume(throwing: CancellationError())
            }
        }
    }

    private actor FakeACPTransport: ACPTransport {
        struct StartCall: Sendable, Equatable {
            let generation: UInt64
            let cliPath: String?
            let isRestart: Bool
        }

        private struct PendingMatch {
            let id: Int
            let request: MatchRequest
            var continuation: CheckedContinuation<MatchSelection, Error>?
            var bufferedResult: Result<MatchSelection, Error>?
            var wasCancelled: Bool = false
        }

        private let orderLog: CallOrderLog
        private(set) var startCalls: [StartCall] = []
        private(set) var stopGenerations: [UInt64] = []
        private var statusContinuations: [UInt64: AsyncStream<ACPStatus>.Continuation] = [:]
        private var pendingMatches: [PendingMatch] = []
        private(set) var receivedRequests: [MatchRequest] = []
        private var immediateError: Error?

        init(orderLog: CallOrderLog = CallOrderLog()) {
            self.orderLog = orderLog
        }

        func setImmediateError(_ error: Error?) {
            immediateError = error
        }

        func start(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus> {
            orderLog.record("acp.start(\(generation))")
            startCalls.append(StartCall(generation: generation, cliPath: cliPath, isRestart: false))
            let (stream, continuation) = AsyncStream<ACPStatus>.makeStream()
            statusContinuations[generation] = continuation
            continuation.yield(.starting)
            return stream
        }

        func restart(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus> {
            orderLog.record("acp.restart(\(generation))")
            startCalls.append(StartCall(generation: generation, cliPath: cliPath, isRestart: true))
            let (stream, continuation) = AsyncStream<ACPStatus>.makeStream()
            statusContinuations[generation] = continuation
            continuation.yield(.starting)
            return stream
        }

        func stop(generation: UInt64) async {
            orderLog.record("acp.stop(\(generation))")
            stopGenerations.append(generation)
            for (_, cont) in statusContinuations {
                cont.finish()
            }
            statusContinuations.removeAll()
        }

        func yieldStatus(_ status: ACPStatus, generation: UInt64) {
            statusContinuations[generation]?.yield(status)
        }

        func match(_ request: MatchRequest) async throws -> MatchSelection {
            receivedRequests.append(request)
            if let immediateError {
                throw immediateError
            }
            try Task.checkCancellation()

            let matchIndex = pendingMatches.count
            pendingMatches.append(
                PendingMatch(id: matchIndex, request: request, continuation: nil, bufferedResult: nil)
            )

            return try await withTaskCancellationHandler {
                try await awaitMatchResult(at: matchIndex)
            } onCancel: {
                Task {
                    await self.cancelMatch(at: matchIndex)
                }
            }
        }

        private func awaitMatchResult(at index: Int) async throws -> MatchSelection {
            try await withCheckedThrowingContinuation { continuation in
                guard index < pendingMatches.count else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if pendingMatches[index].wasCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if let buffered = pendingMatches[index].bufferedResult {
                    pendingMatches[index].bufferedResult = nil
                    continuation.resume(with: buffered)
                } else {
                    pendingMatches[index].continuation = continuation
                }
            }
        }

        private func cancelMatch(at index: Int) {
            guard index < pendingMatches.count else {
                return
            }
            pendingMatches[index].wasCancelled = true
            pendingMatches[index].bufferedResult = nil
            let cont = pendingMatches[index].continuation
            pendingMatches[index].continuation = nil
            cont?.resume(throwing: CancellationError())
        }

        func pendingMatchCount() -> Int {
            pendingMatches.count
        }

        func wasMatchCancelled(at index: Int) -> Bool {
            guard index < pendingMatches.count else {
                return false
            }
            return pendingMatches[index].wasCancelled
        }

        func resolveMatch(at index: Int, with selection: MatchSelection) {
            guard index < pendingMatches.count, !pendingMatches[index].wasCancelled else {
                return
            }
            if let cont = pendingMatches[index].continuation {
                pendingMatches[index].continuation = nil
                cont.resume(returning: selection)
            } else {
                pendingMatches[index].bufferedResult = .success(selection)
            }
        }

        func failMatch(at index: Int, with error: Error) {
            guard index < pendingMatches.count, !pendingMatches[index].wasCancelled else {
                return
            }
            if let cont = pendingMatches[index].continuation {
                pendingMatches[index].continuation = nil
                cont.resume(throwing: error)
            } else {
                pendingMatches[index].bufferedResult = .failure(error)
            }
        }
    }

    private actor FakeAudioService: InterviewAudioService {
        private let orderLog: CallOrderLog
        private(set) var startGenerations: [UInt64] = []
        private(set) var stopGenerations: [UInt64] = []
        private var continuations: [UInt64: AsyncStream<AudioEvent>.Continuation] = [:]

        init(orderLog: CallOrderLog = CallOrderLog()) {
            self.orderLog = orderLog
        }

        func start(generation: UInt64) -> AsyncStream<AudioEvent> {
            orderLog.record("audio.start(\(generation))")
            startGenerations.append(generation)
            let (stream, continuation) = AsyncStream<AudioEvent>.makeStream()
            continuations[generation] = continuation
            return stream
        }

        func stop(generation: UInt64) async {
            orderLog.record("audio.stop(\(generation))")
            stopGenerations.append(generation)
            for (_, cont) in continuations {
                cont.finish()
            }
            continuations.removeAll()
        }

        func emit(_ event: AudioEvent, generation: UInt64) {
            continuations[generation]?.yield(event)
        }
    }

    private actor FakeNoteStore: NoteStore {
        private var currentResult: Result<NoteSnapshot, Error>
        private var importQueue: [Result<NoteSnapshot, Error>] = []
        private(set) var currentCallCount = 0
        private(set) var importedURLs: [URL] = []

        init(initialSnapshot: NoteSnapshot) {
            self.currentResult = .success(initialSnapshot)
        }

        func enqueueImport(_ result: Result<NoteSnapshot, Error>) {
            importQueue.append(result)
        }

        func current() throws -> NoteSnapshot {
            currentCallCount += 1
            return try currentResult.get()
        }

        func importFile(_ url: URL) throws -> NoteSnapshot {
            importedURLs.append(url)
            guard !importQueue.isEmpty else {
                throw NoteStoreError.unreadable
            }
            let next = importQueue.removeFirst()
            let snapshot = try next.get()
            currentResult = .success(snapshot)
            return snapshot
        }
    }

    @MainActor
    private final class FakeSettingsStore: SettingsStore {
        var stored: AppSettings
        private(set) var savedHistory: [AppSettings] = []

        init(initial: AppSettings = AppSettings(isTranscriptVisible: true, textSize: .small, cliPath: nil)) {
            self.stored = initial
        }

        func load() -> AppSettings {
            stored
        }

        func save(_ settings: AppSettings) {
            stored = settings
            savedHistory.append(settings)
        }
    }

    @MainActor
    private final class FakeImportPicker: ImportPicker {
        var markdownURLs: [URL?] = []
        var cliURLs: [URL?] = []
        private(set) var chooseMarkdownCount = 0
        private(set) var chooseCLICount = 0

        func chooseMarkdown() async -> URL? {
            chooseMarkdownCount += 1
            return markdownURLs.isEmpty ? nil : markdownURLs.removeFirst()
        }

        func chooseCLI() async -> URL? {
            chooseCLICount += 1
            return cliURLs.isEmpty ? nil : cliURLs.removeFirst()
        }
    }

    @MainActor
    private final class FakeOverlaySurface: OverlaySurface {
        private(set) var bindCount = 0
        private(set) var unbindCount = 0
        private(set) var showCount = 0
        private(set) var hideCount = 0
        private(set) var toggleCount = 0
        private(set) var renderedStates: [OverlayState] = []
        private var sink: (@MainActor (OverlayAction) -> Void)?

        var latestState: OverlayState? {
            renderedStates.last
        }

        func bind(_ send: @escaping @MainActor (OverlayAction) -> Void) {
            bindCount += 1
            sink = send
        }

        func render(_ state: OverlayState) {
            renderedStates.append(state)
        }

        func showOverlay() {
            showCount += 1
        }

        func hideOverlay() {
            hideCount += 1
        }

        func toggleOverlay() {
            toggleCount += 1
        }

        func unbind() {
            unbindCount += 1
            sink = nil
        }

        func dispatch(_ action: OverlayAction) {
            sink?(action)
        }
    }

    // MARK: - Helpers

    private func makeSnapshot(revision: UInt64, markdown: String) -> NoteSnapshot {
        let parsed = MarkdownNoteParser.parse(markdown)
        return NoteSnapshot(
            revision: revision,
            notes: parsed.notes,
            diagnostics: parsed.diagnostics.map(StoredDiagnostic.init)
        )
    }

    private func makeSelection(
        matched: String,
        alternatives: [String] = [],
        confidence: Double = 0.9,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> MatchSelection {
        let ids = try ([matched] + alternatives).map { raw in
            try XCTUnwrap(NoteID(rawValue: raw), "Invalid NoteID \(raw)", file: file, line: line)
        }
        let altsJSON = alternatives.map { "\"\($0)\"" }.joined(separator: ",")
        let json = "{\"matched_id\":\"\(matched)\",\"alternatives\":[\(altsJSON)],\"confidence\":\(confidence)}"
        return try MatchResponseParser.parse(json, allowedIDs: Set(ids))
    }

    private func makeDetectedQuestion(
        text: String,
        at detectedEnd: ContinuousClock.Instant,
        speechLead: Duration = .milliseconds(500)
    ) -> DetectedQuestion {
        DetectedQuestion(
            segment: TranscriptSegment(text: text, range: .zero..<.seconds(2)),
            speechEnd: detectedEnd.advanced(by: .zero - speechLead),
            detectedEnd: detectedEnd
        )
    }

    @MainActor
    private func waitUntil(
        timeoutIterations: Int = 200,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @MainActor () async -> Bool
    ) async {
        for _ in 0..<timeoutIterations {
            if await condition() {
                return
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("waitUntil timed out after \(timeoutIterations) iterations", file: file, line: line)
    }

    @MainActor
    private func makeHarness(
        initialSnapshot: NoteSnapshot? = nil,
        settings initialSettings: AppSettings = AppSettings(isTranscriptVisible: true, textSize: .small, cliPath: nil),
        clockStart: ContinuousClock.Instant = ContinuousClock().now
    ) -> (
        coordinator: MatchCoordinator,
        transport: FakeACPTransport,
        audio: FakeAudioService,
        store: FakeNoteStore,
        settings: FakeSettingsStore,
        picker: FakeImportPicker,
        surface: FakeOverlaySurface,
        clock: ControlledMatchClock,
        orderLog: CallOrderLog
    ) {
        let log = CallOrderLog()
        let transport = FakeACPTransport(orderLog: log)
        let audio = FakeAudioService(orderLog: log)
        let snap = initialSnapshot ?? makeSnapshot(revision: 1, markdown: Self.revision1Markdown)
        let store = FakeNoteStore(initialSnapshot: snap)
        let settings = FakeSettingsStore(initial: initialSettings)
        let picker = FakeImportPicker()
        let surface = FakeOverlaySurface()
        let clock = ControlledMatchClock(start: clockStart)
        let coordinator = MatchCoordinator(
            transport: transport,
            audio: audio,
            store: store,
            settings: settings,
            picker: picker,
            surface: surface,
            clock: clock
        )
        return (coordinator, transport, audio, store, settings, picker, surface, clock, log)
    }

    // MARK: - Tests

    @MainActor
    func testLaunchReplacesFixtureLoadsSettingsAndDispatchesACPBeforeAudio() async {
        let initialSettings = AppSettings(isTranscriptVisible: false, textSize: .large, cliPath: "/opt/homebrew/bin/agy")
        let h = makeHarness(settings: initialSettings)

        h.coordinator.launch()

        XCTAssertEqual(h.surface.bindCount, 1)
        XCTAssertEqual(h.coordinator.phase, .idle)
        XCTAssertEqual(h.surface.showCount, 0)
        XCTAssertEqual(h.surface.latestState?.content, .empty(transcript: nil, noHit: false))
        XCTAssertEqual(h.surface.latestState?.isTranscriptVisible, false)
        XCTAssertEqual(h.surface.latestState?.textSize, .large)

        await waitUntil { await h.store.currentCallCount == 1 }
        XCTAssertFalse(h.surface.latestState?.importMessages.isEmpty ?? true)

        // Start Interview Mode dispatches ACP before Audio without awaiting ACP readiness.
        h.surface.dispatch(.start)
        XCTAssertEqual(h.coordinator.phase, .listening)
        XCTAssertEqual(h.surface.showCount, 1)

        await waitUntil { h.orderLog.snapshot.count >= 2 }
        XCTAssertEqual(Array(h.orderLog.snapshot.prefix(2)), ["acp.start(1)", "audio.start(1)"])

        let starts = await h.transport.startCalls
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(starts.first?.cliPath, "/opt/homebrew/bin/agy")

        // Repeated start while running is a no-op.
        h.surface.dispatch(.start)
        await Task.yield()
        let startsAfterRepeat = await h.transport.startCalls
        let audioStartsAfterRepeat = await h.audio.startGenerations
        XCTAssertEqual(startsAfterRepeat.count, 1)
        XCTAssertEqual(audioStartsAfterRepeat.count, 1)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testACPWinBeforeDeadlineProjectsDisplayBCAndExcludesMissingQFromRequest() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // Volatile preview updates transcript only without creating a match request.
        await h.audio.emit(.volatile(TranscriptSegment(text: "月面図書館では…", range: .zero..<.seconds(1))), generation: 1)
        await waitUntil { h.surface.latestState?.content == .empty(transcript: "月面図書館では…", noHit: false) }
        let requestsAfterVolatile = await h.transport.receivedRequests
        XCTAssertTrue(requestsAfterVolatile.isEmpty)

        // Fresh detected question starts ACP matching.
        let questionText = "月面図書館ではどんな工夫をしましたか？"
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: questionText, at: t0)), generation: 1)

        await waitUntil { await h.transport.pendingMatchCount() == 1 }
        guard case .matching(let token) = h.coordinator.phase else {
            return XCTFail("Expected .matching phase, got \(h.coordinator.phase)")
        }
        XCTAssertEqual(token, MatchToken(interview: 1, question: 1, revision: 1))

        // Verify privacy boundary: only 3 notes with explicit Q are sent (n002 missing Q omitted).
        let requests = await h.transport.receivedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].transcript, questionText)
        XCTAssertEqual(requests[0].questions.map(\.id.rawValue), ["n001", "n003", "n004"])

        // Valid ACP result registered just before 3.000s wins.
        h.clock.advance(by: .milliseconds(2999))
        let selection = try makeSelection(matched: "n001", alternatives: ["n004", "n003"], confidence: 0.91)
        await h.transport.resolveMatch(at: 0, with: selection)

        await waitUntil { h.coordinator.phase == .listening }
        guard case .selected(let display, let fullAnswer, let expanded) = h.surface.latestState?.content else {
            return XCTFail("Expected selected content")
        }
        XCTAssertEqual(display.id, NoteID(rawValue: "n001"))
        XCTAssertEqual(display.source, .agy)
        XCTAssertEqual(display.candidates.map(\.id.rawValue), ["n001", "n004", "n003"])
        XCTAssertEqual(display.rows.map(\.number), [1, 2])
        XCTAssertEqual(display.transcript, questionText)
        XCTAssertNotNil(fullAnswer)
        XCTAssertFalse(expanded)

        // Toggle Display C works when full answer exists.
        h.coordinator.send(.shortcut(.toggleAnswer))
        XCTAssertEqual(h.surface.latestState?.content.isAnswerExpanded, true)

        // Candidate slot 3 selects n003 (which has no full answer), preserves candidate order, resets C to B.
        h.coordinator.send(.shortcut(.selectCandidate(3)))
        guard case .selected(let slot3Display, let slot3Answer, let slot3Expanded) = h.surface.latestState?.content else {
            return XCTFail("Expected selected content after slot switch")
        }
        XCTAssertEqual(slot3Display.id, NoteID(rawValue: "n003"))
        XCTAssertEqual(slot3Display.source, .manual)
        XCTAssertEqual(slot3Display.candidates.map(\.id.rawValue), ["n001", "n004", "n003"])
        XCTAssertNil(slot3Answer)
        XCTAssertFalse(slot3Expanded)

        // Toggle answer stays disabled when full answer is absent.
        h.coordinator.send(.shortcut(.toggleAnswer))
        XCTAssertEqual(h.surface.latestState?.content.isAnswerExpanded, false)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testExactDeadlineValidatedFirstWinsAndIgnoresSubsequentExpiry() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: t0)), generation: 1)
        await waitUntil {
            await h.transport.pendingMatchCount() == 1 && h.clock.activeSleeperCount == 1
        }

        // Advance to exact 3.000s deadline and register validated ACP BEFORE waking sleeper.
        h.clock.advance(by: .seconds(3))
        let selection = try makeSelection(matched: "n001", alternatives: ["n004"], confidence: 0.92)
        await h.transport.resolveMatch(at: 0, with: selection)

        await waitUntil { h.coordinator.phase == .listening }
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n001"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .agy)

        // Subsequent expiry wake cannot overwrite the winning ACP selection.
        h.clock.wakeDueSleepers()
        await Task.yield()
        XCTAssertEqual(h.coordinator.phase, .listening)
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n001"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .agy)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testExactDeadlineExpiryWinsPublishesLocalOnceAndDiscardsLateACP() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        let questionText = "砂嵐の日に防塵カバーで機材をどう守りましたか？"
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: questionText, at: t0)), generation: 1)
        await waitUntil {
            await h.transport.pendingMatchCount() == 1 && h.clock.activeSleeperCount == 1
        }

        // Advance to exact 3.000s deadline and wake sleeper first.
        h.clock.advance(by: .seconds(3))
        h.clock.wakeDueSleepers()

        await waitUntil {
            if case .fallback = h.coordinator.phase {
                return h.surface.latestState?.content.display?.source == .local
            }
            return false
        }

        guard case .fallback(let token) = h.coordinator.phase else {
            return XCTFail("Expected fallback phase")
        }
        XCTAssertEqual(token.question, 1)
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .local)

        let renderCountAfterFallback = h.surface.renderedStates.count
        await waitUntil { await h.transport.wasMatchCancelled(at: 0) }

        // Even if a late ACP selection somehow attempted delivery, it cannot overwrite fallback.
        let lateSelection = try makeSelection(matched: "n001", alternatives: [], confidence: 0.95)
        await h.transport.resolveMatch(at: 0, with: lateSelection)
        await Task.yield()

        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .local)
        XCTAssertEqual(h.surface.renderedStates.count, renderCountAfterFallback)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testDelayedTimerPastDeadlineForcesLocalEvenWhenACPReturnsFirst() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "防塵カバーの点検について教えてください。", at: t0)), generation: 1)
        await waitUntil {
            await h.transport.pendingMatchCount() == 1 && h.clock.activeSleeperCount == 1
        }

        // Advance clock past deadline WITHOUT waking the timer, then deliver ACP result.
        h.clock.advance(by: .milliseconds(3001))
        let lateSelection = try makeSelection(matched: "n001", alternatives: [], confidence: 0.99)
        await h.transport.resolveMatch(at: 0, with: lateSelection)

        await waitUntil {
            if case .fallback = h.coordinator.phase {
                return h.surface.latestState?.content.display?.source == .local
            }
            return false
        }

        // Local fallback won, NOT late ACP n001.
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .local)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testEarlyTimerWakeRearmsAndAllowsValidACPWin() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: t0)), generation: 1)
        await waitUntil {
            await h.transport.pendingMatchCount() == 1 && h.clock.activeSleeperCount == 1
        }

        // Wake sleeper early at 1.5s — coordinator must re-arm and stay pending.
        h.clock.advance(by: .milliseconds(1500))
        h.clock.wakeAllSleepers()
        await waitUntil { h.clock.activeSleeperCount == 1 }

        guard case .matching = h.coordinator.phase else {
            return XCTFail("Expected coordinator to remain in .matching after early wake")
        }

        // Valid ACP arrives at 2.0s and wins.
        h.clock.advance(by: .milliseconds(500))
        let selection = try makeSelection(matched: "n001", alternatives: ["n004"])
        await h.transport.resolveMatch(at: 0, with: selection)

        await waitUntil { h.coordinator.phase == .listening }
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n001"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .agy)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testImmediateFailureAndNoHitRetainTranscriptAndManualSearch() async {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // Immediate transport failure with no local keyword hit.
        await h.transport.setImmediateError(MatchTransportError.offline)
        let unmatchedTranscript = "zzzz_unmatched_query_9999？"
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: unmatchedTranscript, at: t0)), generation: 1)

        await waitUntil {
            if case .fallback = h.coordinator.phase {
                return h.surface.latestState?.content == .empty(transcript: unmatchedTranscript, noHit: true)
            }
            return false
        }

        XCTAssertEqual(
            h.surface.latestState?.content,
            .empty(transcript: unmatchedTranscript, noHit: true)
        )

        // Manual search remains fully usable offline, including missing-Q notes.
        h.coordinator.send(.shortcut(.openSearch))
        XCTAssertEqual(h.coordinator.phase, .manual)
        h.coordinator.send(.queryChanged("水分センサー"))
        await waitUntil {
            !(h.surface.latestState?.search?.results.isEmpty ?? true)
        }
        XCTAssertEqual(h.surface.latestState?.search?.results.first?.id, NoteID(rawValue: "n002"))

        await h.coordinator.shutdown()
    }

    @MainActor
    func testRapidSupersessionManualOverrideClockBarrierAndDismissRestore() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // Q1 starts matching.
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "月面図書館の工夫は？", at: t0)), generation: 1)
        await waitUntil { await h.transport.pendingMatchCount() == 1 }

        // Q2 immediately supersedes Q1.
        let t1 = t0.advanced(by: .milliseconds(200))
        h.clock.set(t1)
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "砂嵐の日の対応は？", at: t1)), generation: 1)
        await waitUntil {
            let pending = await h.transport.pendingMatchCount()
            let cancelled = await h.transport.wasMatchCancelled(at: 0)
            return pending == 2 && cancelled
        }

        // Open search while Q2 is matching -> phase becomes .manual; slot/answer commands ignored while focused.
        h.coordinator.send(.shortcut(.openSearch))
        XCTAssertEqual(h.coordinator.phase, .manual)
        h.coordinator.send(.shortcut(.selectCandidate(1)))
        h.coordinator.send(.shortcut(.toggleAnswer))
        XCTAssertEqual(h.coordinator.phase, .manual)

        // Q2 finishes behind search; dismissing without choice restores Q2's outcome.
        let q2Selection = try makeSelection(matched: "n004", alternatives: ["n001"])
        await h.transport.resolveMatch(at: 1, with: q2Selection)
        await waitUntil { h.surface.latestState?.content.display?.id == NoteID(rawValue: "n004") }
        XCTAssertEqual(h.coordinator.phase, .manual)

        h.coordinator.send(.shortcut(.dismissSearch))
        XCTAssertEqual(h.coordinator.phase, .listening)
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .agy)

        // Start Q3, then choose manual search result -> invalidates Q3 and records clock barrier.
        let t2 = t1.advanced(by: .seconds(1))
        h.clock.set(t2)
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "配達ミス対策は？", at: t2)), generation: 1)
        await waitUntil { await h.transport.pendingMatchCount() == 3 }

        h.coordinator.send(.shortcut(.openSearch))
        h.coordinator.send(.queryChanged("水分センサー"))
        await waitUntil { h.surface.latestState?.search?.results.first?.id == NoteID(rawValue: "n002") }

        let currentSearchVersion = try XCTUnwrap(h.surface.latestState?.search?.version)
        // Stale version click is ignored.
        h.coordinator.send(.chooseResult(version: currentSearchVersion &- 1, id: try XCTUnwrap(NoteID(rawValue: "n002"))))
        XCTAssertEqual(h.coordinator.phase, .manual)

        // Valid version click publishes manual selection as sole candidate and cancels Q3.
        let barrierTime = t2.advanced(by: .milliseconds(500))
        h.clock.set(barrierTime)
        h.coordinator.send(.chooseResult(version: currentSearchVersion, id: try XCTUnwrap(NoteID(rawValue: "n002"))))

        XCTAssertEqual(h.coordinator.phase, .listening)
        XCTAssertNil(h.surface.latestState?.search)
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n002"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .manual)
        XCTAssertEqual(h.surface.latestState?.content.display?.candidates.map(\.id.rawValue), ["n002"])
        await waitUntil { await h.transport.wasMatchCancelled(at: 2) }

        // A queued question detected at or before barrierTime is discarded.
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "月面図書館の工夫は？", at: barrierTime)), generation: 1)
        await Task.yield()
        let countAfterBarrierQuestion = await h.transport.pendingMatchCount()
        XCTAssertEqual(countAfterBarrierQuestion, 3)
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n002"))

        await h.coordinator.shutdown()
    }

    @MainActor
    func testSuccessfulImportResetsSessionRestartsACPAndRejectsFailedImportWithoutLosingState() async throws {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // Start a pending match on revision 1.
        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "月面図書館の工夫は？", at: t0)), generation: 1)
        await waitUntil { await h.transport.pendingMatchCount() == 1 }

        // Import revision 2 (which reuses NoteID n001 for a completely different note!).
        let rev2 = makeSnapshot(revision: 2, markdown: Self.revision2Markdown)
        await h.store.enqueueImport(.success(rev2))
        h.picker.markdownURLs = [URL(fileURLWithPath: "/tmp/fictional-rev2.md")]

        h.clock.advance(by: .milliseconds(300))
        h.coordinator.send(.importNotes)

        await waitUntil {
            let calls = await h.transport.startCalls
            return calls.count == 2 && calls[1].isRestart
        }

        // Session cleared, ACP restarted, old Q1 cancelled, phase back to listening.
        XCTAssertEqual(h.coordinator.phase, .listening)
        XCTAssertEqual(h.surface.latestState?.content, .empty(transcript: nil, noHit: false))
        XCTAssertNil(h.surface.latestState?.search)
        await waitUntil { await h.transport.wasMatchCancelled(at: 0) }

        // Failed import updates diagnostics only and preserves revision 2 notes and state.
        let rejectedDiagnostic = StoredDiagnostic(
            severity: .error,
            code: .noNotes,
            line: 1,
            sectionLine: nil,
            message: "No usable note headings were found."
        )
        await h.store.enqueueImport(.failure(NoteStoreError.rejected([rejectedDiagnostic])))
        h.picker.markdownURLs = [URL(fileURLWithPath: "/tmp/fictional-bad.md")]

        h.coordinator.send(.importNotes)
        await waitUntil {
            h.surface.latestState?.importMessages.first?.contains("Import rejected") == true
        }

        // ACP was NOT restarted for failed import; revision 2 notes remain searchable!
        let startCalls = await h.transport.startCalls
        XCTAssertEqual(startCalls.count, 2)

        h.coordinator.send(.shortcut(.openSearch))
        h.coordinator.send(.queryChanged("水温計"))
        await waitUntil { h.surface.latestState?.search?.results.first?.id == NoteID(rawValue: "n001") }
        XCTAssertEqual(h.surface.latestState?.search?.results.first?.title, "海底農場の水温管理")

        await h.coordinator.shutdown()
    }

    @MainActor
    func testCLIPathChangeWhileRunningFallsBackPendingAndRestartsACP() async {
        let t0 = ContinuousClock().now
        let h = makeHarness(clockStart: t0)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        await h.audio.emit(.questionEnd(makeDetectedQuestion(text: "防塵カバーについて教えてください。", at: t0)), generation: 1)
        await waitUntil { await h.transport.pendingMatchCount() == 1 }

        h.picker.cliURLs = [URL(fileURLWithPath: "/usr/local/bin/agy")]
        h.coordinator.send(.chooseCLI)

        await waitUntil {
            let calls = await h.transport.startCalls
            return calls.count == 2 &&
                calls[1].isRestart &&
                calls[1].cliPath == "/usr/local/bin/agy" &&
                h.surface.latestState?.content.display?.source == .local
        }

        // Pending question committed local fallback and audio was NOT restarted.
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .local)
        XCTAssertEqual(h.settings.stored.cliPath, "/usr/local/bin/agy")
        let audioStarts = await h.audio.startGenerations
        XCTAssertEqual(audioStarts, [1])

        // Reset CLI persists nil and restarts ACP.
        h.coordinator.send(.resetCLI)
        await waitUntil {
            let calls = await h.transport.startCalls
            return calls.count == 3 && calls[2].isRestart && calls[2].cliPath == nil
        }
        XCTAssertNil(h.settings.stored.cliPath)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testStatusSurfacingTerminalFailureRetainsGuidanceAndShutdownUnbinds() async {
        let h = makeHarness()
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // Surface quiet ACP & audio statuses without breaking flow.
        await h.transport.yieldStatus(.missingCLI, generation: 1)
        await waitUntil { h.surface.latestState?.acpStatus?.contains("CLI not found") == true }

        await h.transport.yieldStatus(.loggedOut, generation: 1)
        await waitUntil { h.surface.latestState?.acpStatus?.contains("not signed in") == true }

        await h.transport.yieldStatus(.quota, generation: 1)
        await waitUntil { h.surface.latestState?.acpStatus?.contains("quota") == true }

        await h.audio.emit(.status(.downloading(fraction: 0.5)), generation: 1)
        await waitUntil { h.surface.latestState?.audioStatus?.contains("50%") == true }

        // Terminal permission failure stops session, enters idle, retains failure guidance.
        await h.audio.emit(.status(.failed(.denied(.systemAudio))), generation: 1)
        await waitUntil { h.coordinator.phase == .idle }

        XCTAssertEqual(h.surface.latestState?.isRunning, false)
        XCTAssertEqual(h.surface.latestState?.content, .empty(transcript: nil, noHit: false))
        XCTAssertTrue(h.surface.latestState?.audioStatus?.contains("permission denied") == true)

        await waitUntil {
            let audioStops = await h.audio.stopGenerations
            let acpStops = await h.transport.stopGenerations
            return !audioStops.isEmpty && !acpStops.isEmpty
        }

        // Manual search still works while idle after capture failure.
        h.coordinator.send(.shortcut(.openSearch))
        XCTAssertEqual(h.coordinator.phase, .manual)
        h.coordinator.send(.queryChanged("返却箱"))
        await waitUntil { h.surface.latestState?.search?.results.first?.id == NoteID(rawValue: "n001") }

        // Shutdown unbinds surface and awaits teardown.
        await h.coordinator.shutdown()
        XCTAssertEqual(h.surface.unbindCount, 1)
        XCTAssertEqual(h.coordinator.phase, .idle)
    }
}
