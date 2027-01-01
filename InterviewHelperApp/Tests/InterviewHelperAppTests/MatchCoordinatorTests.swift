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
        private var returnsMatchAfterCancellation = false
        private(set) var resolvedMatchCount = 0

        func allowLateMatchResult() {
            returnsMatchAfterCancellation = true
        }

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

        func match(
            _ request: MatchRequest,
            canDispatch: @escaping @Sendable () -> Bool
        ) async throws -> MatchSelection {
            guard canDispatch() else {
                throw MatchTransportError.timeout
            }
            receivedRequests.append(request)
            if let immediateError {
                throw immediateError
            }
            try Task.checkCancellation()

            let matchIndex = pendingMatches.count
            pendingMatches.append(
                PendingMatch(id: matchIndex, request: request, continuation: nil, bufferedResult: nil)
            )

            let selection = try await withTaskCancellationHandler {
                try await awaitMatchResult(at: matchIndex)
            } onCancel: {
                Task {
                    await self.cancelMatch(at: matchIndex)
                }
            }
            resolvedMatchCount += 1
            return selection
        }

        private func awaitMatchResult(at index: Int) async throws -> MatchSelection {
            try await withCheckedThrowingContinuation { continuation in
                guard index < pendingMatches.count else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if pendingMatches[index].wasCancelled && !returnsMatchAfterCancellation {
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
            guard !returnsMatchAfterCancellation else { return }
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
            guard index < pendingMatches.count,
                  returnsMatchAfterCancellation || !pendingMatches[index].wasCancelled
            else { return }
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
        private(set) var startProviders: [TranscriptionProviderKind] = []
        private(set) var stopGenerations: [UInt64] = []
        private var continuations: [UInt64: AsyncStream<AudioEvent>.Continuation] = [:]

        init(orderLog: CallOrderLog = CallOrderLog()) {
            self.orderLog = orderLog
        }

        func start(generation: UInt64) -> AsyncStream<AudioEvent> {
            start(generation: generation, provider: .apple)
        }

        func start(generation: UInt64, provider: TranscriptionProviderKind) -> AsyncStream<AudioEvent> {
            startProviders.append(provider)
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

        private var suspendCurrent: Bool
        private var currentEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var currentReleaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var hasEnteredCurrent = false

        private var suspendImport = false
        private var importEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var importReleaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var hasEnteredImport = false

        init(initialSnapshot: NoteSnapshot, suspendCurrent: Bool = false) {
            self.currentResult = .success(initialSnapshot)
            self.suspendCurrent = suspendCurrent
        }

        func setSuspendImport(_ suspend: Bool) {
            suspendImport = suspend
            if !suspend {
                releaseImport()
            } else {
                hasEnteredImport = false
            }
        }

        func waitUntilImportEntered() async {
            if hasEnteredImport {
                return
            }
            await withCheckedContinuation { cont in
                importEnteredWaiters.append(cont)
            }
        }

        func releaseImport() {
            suspendImport = false
            let waiters = importReleaseWaiters
            importReleaseWaiters.removeAll()
            for cont in waiters {
                cont.resume()
            }
        }

        func enqueueImport(_ result: Result<NoteSnapshot, Error>) {
            importQueue.append(result)
        }

        func waitUntilCurrentEntered() async {
            if hasEnteredCurrent {
                return
            }
            await withCheckedContinuation { cont in
                currentEnteredWaiters.append(cont)
            }
        }

        func releaseCurrent() {
            suspendCurrent = false
            let waiters = currentReleaseWaiters
            currentReleaseWaiters.removeAll()
            for cont in waiters {
                cont.resume()
            }
        }

        func current() async throws -> NoteSnapshot {
            currentCallCount += 1
            hasEnteredCurrent = true
            let entered = currentEnteredWaiters
            currentEnteredWaiters.removeAll()
            for cont in entered {
                cont.resume()
            }
            if suspendCurrent {
                await withCheckedContinuation { cont in
                    currentReleaseWaiters.append(cont)
                }
            }
            return try currentResult.get()
        }

        func importFile(_ url: URL) async throws -> NoteSnapshot {
            importedURLs.append(url)
            hasEnteredImport = true
            let entered = importEnteredWaiters
            importEnteredWaiters.removeAll()
            for cont in entered {
                cont.resume()
            }
            if suspendImport {
                await withCheckedContinuation { cont in
                    importReleaseWaiters.append(cont)
                }
            }
            guard !importQueue.isEmpty else {
                throw NoteStoreError.unreadable
            }
            let next = importQueue.removeFirst()
            let snapshot = try next.get()
            currentResult = .success(snapshot)
            return snapshot
        }
    }

    private final class ControllableWorkExecutor: LiveMatchWorkExecutor, @unchecked Sendable {
        private let inner = ConcurrentLiveMatchWorker()
        private let lock = NSLock()

        private var holdLocalRank = false
        private var localRankEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var localRankReleaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var localRankEnteredCount = 0

        private var holdFirstSearch = false
        private var searchEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var searchReleaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var searchHeldOnce = false
        private var executedSearchQueries: [String] = []
        private var skippedSearchQueries: [String] = []

        func setHoldLocalRank(_ hold: Bool) {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                holdLocalRank = hold
                guard !hold else { return [] }
                let list = localRankReleaseWaiters
                localRankReleaseWaiters.removeAll()
                return list
            }
            for cont in waiters { cont.resume() }
        }

        func waitUntilLocalRankEntered(count: Int = 1) async {
            await withCheckedContinuation { cont in
                let ready: Bool = lock.withLock {
                    if localRankEnteredCount >= count { return true }
                    localRankEnteredWaiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }

        func setHoldFirstSearch(_ hold: Bool) {
            lock.withLock {
                holdFirstSearch = hold
                searchHeldOnce = false
            }
        }

        func waitUntilSearchEntered() async {
            await withCheckedContinuation { cont in
                let ready: Bool = lock.withLock {
                    if searchHeldOnce { return true }
                    searchEnteredWaiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }

        func releaseHeldSearch() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                holdFirstSearch = false
                let list = searchReleaseWaiters
                searchReleaseWaiters.removeAll()
                return list
            }
            for cont in waiters { cont.resume() }
        }

        var searchExecutionLog: (executed: [String], skipped: [String]) {
            lock.withLock { (executedSearchQueries, skippedSearchQueries) }
        }

        func prepareRequest(transcript: String, notes: [Note]) async -> MatchRequest? {
            await inner.prepareRequest(transcript: transcript, notes: notes)
        }

        func rankLocal(query: String, in notes: [Note], limit: Int) async -> [RankedNote] {
            let (shouldHold, enteredWaiters) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                localRankEnteredCount += 1
                let list = localRankEnteredWaiters
                localRankEnteredWaiters.removeAll()
                return (holdLocalRank, list)
            }
            for cont in enteredWaiters { cont.resume() }

            if shouldHold {
                await withCheckedContinuation { cont in
                    let stillHeld: Bool = lock.withLock {
                        guard holdLocalRank else { return false }
                        localRankReleaseWaiters.append(cont)
                        return true
                    }
                    if !stillHeld { cont.resume() }
                }
            }
            return await inner.rankLocal(query: query, in: notes, limit: limit)
        }

        func rankSearchCandidates(
            query: String,
            in notes: [Note],
            version: UInt64,
            isCurrent: @escaping @Sendable (UInt64) -> Bool
        ) async -> [Candidate]? {
            let (shouldHold, enteredWaiters) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                if holdFirstSearch && !searchHeldOnce {
                    searchHeldOnce = true
                    let list = searchEnteredWaiters
                    searchEnteredWaiters.removeAll()
                    return (true, list)
                }
                return (false, [])
            }
            for cont in enteredWaiters { cont.resume() }

            if shouldHold {
                await withCheckedContinuation { cont in
                    let stillHeld: Bool = lock.withLock {
                        guard holdFirstSearch else { return false }
                        searchReleaseWaiters.append(cont)
                        return true
                    }
                    if !stillHeld { cont.resume() }
                }
            }

            if Task.isCancelled || !isCurrent(version) {
                lock.withLock { skippedSearchQueries.append(query) }
                return nil
            }
            lock.withLock { executedSearchQueries.append(query) }
            return await inner.rankSearchCandidates(
                query: query,
                in: notes,
                version: version,
                isCurrent: isCurrent
            )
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
        var suspendCLI = false
        private(set) var chooseMarkdownCount = 0
        private(set) var chooseCLICount = 0
        private var cliEnteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var cliReleaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var hasEnteredCLI = false

        func waitUntilCLIEntered() async {
            if hasEnteredCLI {
                return
            }
            await withCheckedContinuation { cont in
                cliEnteredWaiters.append(cont)
            }
        }

        func releaseCLI() {
            suspendCLI = false
            let waiters = cliReleaseWaiters
            cliReleaseWaiters.removeAll()
            for cont in waiters {
                cont.resume()
            }
        }

        func chooseMarkdown() async -> URL? {
            chooseMarkdownCount += 1
            return markdownURLs.isEmpty ? nil : markdownURLs.removeFirst()
        }

        func chooseCLI() async -> URL? {
            chooseCLICount += 1
            hasEnteredCLI = true
            let entered = cliEnteredWaiters
            cliEnteredWaiters.removeAll()
            for cont in entered {
                cont.resume()
            }
            if suspendCLI {
                await withCheckedContinuation { cont in
                    cliReleaseWaiters.append(cont)
                }
            }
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
            segment: TranscriptSegment(text: text, range: Duration.zero..<Duration.seconds(2)),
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
        XCTFail("waitUntil timed out before condition became true", file: file, line: line)
    }

    private actor FailingModelDownloader: TinyASRAssetDownloader {
        private(set) var calls = 0

        func download(
            url: URL, to destination: URL, expectedBytes: Int64,
            onProgress: @escaping @Sendable (Int64, Int64) -> Void
        ) async throws {
            calls += 1
            throw TinyASRModelInstallerError.downloadFailed("Fictional test failure")
        }
    }

    @MainActor
    private func makeHarness(
        initialSnapshot: NoteSnapshot? = nil,
        suspendInitialLoad: Bool = false,
        settings initialSettings: AppSettings = AppSettings(isTranscriptVisible: true, textSize: .small, cliPath: nil),
        clockStart: ContinuousClock.Instant = ContinuousClock().now,
        workExecutor: any LiveMatchWorkExecutor = ConcurrentLiveMatchWorker(),
        tinyASRModel: TinyASRModelProvisioning? = nil,
        audioOverride: (any InterviewAudioService)? = nil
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
        let store = FakeNoteStore(initialSnapshot: snap, suspendCurrent: suspendInitialLoad)
        let settings = FakeSettingsStore(initial: initialSettings)
        let picker = FakeImportPicker()
        let surface = FakeOverlaySurface()
        let clock = ControlledMatchClock(start: clockStart)
        let coordinator = MatchCoordinator(
            transport: transport,
            audio: audioOverride ?? audio,
            store: store,
            settings: settings,
            picker: picker,
            surface: surface,
            clock: clock,
            workExecutor: workExecutor,
            tinyASRModel: tinyASRModel
        )
        return (coordinator, transport, audio, store, settings, picker, surface, clock, log)
    }

    // MARK: - Tests

    @MainActor
    func testTinyASRDownloadFailureAllowsRetryAndSerializesModelActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let downloader = FailingModelDownloader()
        let installer = TinyASRModelInstaller(rootURL: root, downloader: downloader)
        let hash = String(repeating: "a", count: 64)
        let assets = try [(TinyASRModelAssetRole.modelPack, "fixture.tzf"), (.vad, "fixture.onnx")].map { role, file in
            TinyASRModelAsset(
                id: role.rawValue, role: role, providerCompatibilityRevision: "fixture",
                upstreamRevision: "fixture", locale: "ja-JP",
                url: try XCTUnwrap(URL(string: "https://example.com/\(file)")),
                downloadBytes: 10, sha256: hash, maxExtractedBytes: 10,
                expectedFiles: [TinyASRExpectedFile(relativePath: file, exactBytes: 10, sha256: hash)]
            )
        }
        let manifest = TinyASRModelManifest(manifestVersion: "fixture", assets: assets)
        let versionDirectory = root.appendingPathComponent("versions/fixture")
        try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        let pointer = TinyASRActivePointer(manifestVersion: "fixture", installedAtISO8601: "2027-01-01T00:00:00Z", totalBytes: 20)
        try JSONEncoder().encode(pointer).write(to: root.appendingPathComponent("active.json"))

        let h = makeHarness(tinyASRModel: TinyASRModelProvisioning(installer: installer, manifest: manifest))
        h.coordinator.launch()
        await waitUntil { h.coordinator.lastRenderedState.tinyASRCanDownload }
        XCTAssertEqual(h.coordinator.lastRenderedState.tinyASRDownloadSizeBytes, 20)

        h.coordinator.send(.downloadTinyASRModel)
        XCTAssertEqual(h.coordinator.lastRenderedState.tinyASRDownloadProgress, 0)
        h.coordinator.send(.downloadTinyASRModel)
        h.coordinator.send(.deleteTinyASRModel)
        await waitUntil { h.coordinator.lastRenderedState.tinyASRCanDownload }
        let calls = await downloader.calls
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(h.coordinator.lastRenderedState.tinyASRModelStatus?.contains("Model download failed") == true)
        XCTAssertTrue(h.coordinator.lastRenderedState.tinyASRCanDelete)
        let pointerAfterFailure = await installer.activePointer()
        XCTAssertEqual(pointerAfterFailure, pointer)

        h.coordinator.send(.deleteTinyASRModel)
        await waitUntil { h.coordinator.lastRenderedState.tinyASRCanDownload }
        XCTAssertFalse(h.coordinator.lastRenderedState.tinyASRCanDelete)
        let pointerAfterDeletion = await installer.activePointer()
        XCTAssertNil(pointerAfterDeletion)
        await h.coordinator.shutdown()
    }

    @MainActor
    func testTranscriptionPreferenceAppliesAtNextStart() async {
        let h = makeHarness()
        h.coordinator.launch()
        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations.count == 1 }
        let firstGeneration = await h.audio.startGenerations.first
        guard let firstGeneration else { return }
        await h.audio.emit(.providerSelected(.apple, fallbackReason: nil), generation: firstGeneration)
        await waitUntil { h.coordinator.lastRenderedState.activeTranscriptionProvider == .apple }

        h.coordinator.send(.setTranscriptionProvider(.tinyASR))
        XCTAssertEqual(h.settings.stored.transcriptionProvider, .tinyASR)
        XCTAssertEqual(h.coordinator.lastRenderedState.activeTranscriptionProvider, .apple)

        h.coordinator.send(.stop)
        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations.count == 2 }
        let providers = await h.audio.startProviders
        XCTAssertEqual(providers, [.apple, .tinyASR])
        guard let secondGeneration = await h.audio.startGenerations.last else { return }
        await h.audio.emit(.providerSelected(.apple, fallbackReason: "Model missing"), generation: secondGeneration)
        await waitUntil { h.coordinator.lastRenderedState.transcriptionFallbackReason == "Model missing" }
        XCTAssertEqual(h.coordinator.lastRenderedState.activeTranscriptionProvider, .apple)
        XCTAssertEqual(h.settings.stored.transcriptionProvider, .tinyASR)
        await h.coordinator.shutdown()
    }

    @MainActor
    func testFailureInvalidatesMatchAndClearsPreviewBeforeCaptureStops() async throws {
        let start = ContinuousClock().now
        let capture = SystemAudioTests.MockCaptureBackend()
        let provider = SystemAudioTests.MockSTTProvider(id: .apple)
        let audio = SystemAudioService(captureBackend: capture, provider: provider)
        let h = makeHarness(clockStart: start, audioOverride: audio)
        await h.transport.allowLateMatchResult()

        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }
        h.coordinator.send(.start)
        await waitUntil { h.coordinator.lastRenderedState.activeTranscriptionProvider == .apple }

        let captureSession = try XCTUnwrap(capture.session(for: 1))
        let session = try XCTUnwrap(provider.session(for: 1))
        let release = captureSession.stallStop()
        defer { release.finish() }

        let speech = Duration.zero..<Duration.seconds(1)
        captureSession.sendEvent(.activity(range: speech, isSpeechActive: true, observedAt: start))
        captureSession.sendEvent(.activity(
            range: .seconds(1) ..< .seconds(2), isSpeechActive: false, observedAt: start + .seconds(1)
        ))
        session.send(STTTranscriptEvent(
            generation: 1, segmentID: 1, range: speech,
            text: "月面図書館ではどんな工夫をしましたか？", isFinal: true
        ))
        await waitUntil { await h.transport.pendingMatchCount() == 1 }

        let preview = "次の質問です"
        session.send(STTTranscriptEvent(
            generation: 1, segmentID: 2, range: .seconds(2) ..< .seconds(3),
            text: preview, isFinal: false
        ))
        await waitUntil { h.coordinator.lastRenderedState.content == .empty(transcript: preview, noHit: false) }

        captureSession.sendEvent(.failure(.capture))
        await waitUntil { captureSession.stopCount == 1 && !h.coordinator.lastRenderedState.isRunning }
        XCTAssertEqual(h.coordinator.lastRenderedState.content, .empty(transcript: nil, noHit: false))
        XCTAssertEqual(session.cancelCount, 0)

        await waitUntil { await h.transport.wasMatchCancelled(at: 0) }
        let lateSelection = try makeSelection(matched: "n001", alternatives: ["n004"])
        await h.transport.resolveMatch(at: 0, with: lateSelection)
        await waitUntil { await h.transport.resolvedMatchCount == 1 }
        h.coordinator.send(.shortcut(.openSearch))
        h.coordinator.send(.queryChanged("水分センサー"))
        await waitUntil { h.coordinator.lastRenderedState.search?.results.first?.id == NoteID(rawValue: "n002") }
        XCTAssertNil(h.coordinator.lastRenderedState.content.display)
        XCTAssertEqual(session.cancelCount, 0)

        release.finish()
        await waitUntil { session.cancelCount == 1 }
    }

    @MainActor
    func testTinyASRCaptureFailuresDoNotOfferAppleRetry() async {
        for failure: AudioFailure in [.capture, .conversion, .discontinuity, .denied(.systemAudio)] {
            let h = makeHarness(settings: AppSettings(
                isTranscriptVisible: true, textSize: .small, cliPath: nil, transcriptionProvider: .tinyASR
            ))
            h.coordinator.launch()
            h.coordinator.send(.start)
            await waitUntil { await h.audio.startGenerations.count == 1 }
            guard let generation = await h.audio.startGenerations.first else { return }
            await h.audio.emit(.providerSelected(.tinyASR, fallbackReason: nil), generation: generation)
            await h.audio.emit(.status(.failed(failure)), generation: generation)
            await waitUntil { !h.coordinator.lastRenderedState.isRunning }
            XCTAssertFalse(h.coordinator.lastRenderedState.canRetryWithApple)
            h.coordinator.send(.shortcut(.openSearch))
            XCTAssertNotNil(h.coordinator.lastRenderedState.search)
            await h.coordinator.shutdown()
        }
    }

    @MainActor
    func testTinyASRFailureAllowsManualSearchAndOneSessionAppleRetry() async {
        let h = makeHarness(settings: AppSettings(
            isTranscriptVisible: true, textSize: .small, cliPath: nil, transcriptionProvider: .tinyASR
        ))
        h.coordinator.launch()
        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations.count == 1 }
        guard let generation = await h.audio.startGenerations.first else { return }
        await h.audio.emit(.providerSelected(.tinyASR, fallbackReason: nil), generation: generation)
        await h.audio.emit(.status(.failed(.analysis)), generation: generation)
        await waitUntil { h.coordinator.lastRenderedState.canRetryWithApple }
        XCTAssertFalse(h.coordinator.lastRenderedState.isRunning)
        XCTAssertNil(h.coordinator.lastRenderedState.activeTranscriptionProvider)

        h.coordinator.send(.shortcut(.openSearch))
        XCTAssertNotNil(h.coordinator.lastRenderedState.search)
        h.coordinator.send(.retryWithApple)
        await waitUntil { await h.audio.startGenerations.count == 2 }
        let providers = await h.audio.startProviders
        XCTAssertEqual(providers, [.tinyASR, .apple])
        XCTAssertEqual(h.settings.stored.transcriptionProvider, .tinyASR)
        await h.coordinator.shutdown()
    }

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
        await h.audio.emit(.volatile(TranscriptSegment(text: "月面図書館では…", range: Duration.zero..<Duration.seconds(1))), generation: 1)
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
        // n001 has 3 keywords ("返却箱, 色分け, 月面図書館") and 2 starters, producing 3 numbered DisplayRows.
        XCTAssertEqual(display.rows.map(\.number), [1, 2, 3])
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
            let count = await h.transport.pendingMatchCount()
            let cancelled = await h.transport.wasMatchCancelled(at: 0)
            return count == 2 && cancelled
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
        let rev1 = makeSnapshot(revision: 1, markdown: Self.revision1Markdown)
        let h = makeHarness(initialSnapshot: rev1, clockStart: t0)
        h.coordinator.launch()
        await waitUntil { h.surface.latestState?.noteCount == rev1.notes.count }
        XCTAssertEqual(h.surface.latestState?.noteCount, rev1.notes.count)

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
        XCTAssertEqual(h.surface.latestState?.noteCount, rev2.notes.count)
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
        XCTAssertEqual(h.surface.latestState?.noteCount, rev2.notes.count)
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

    // MARK: - M6, M8 & M10 Regression Tests

    @MainActor
    func testM6DelayedActivityPreservesFullBudgetAndDelayedDeliveryConsumesBudget() async throws {
        let origin = ContinuousClock().now
        let h = makeHarness(clockStart: origin)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // Establish a manual barrier at origin + 2.8s.
        h.clock.set(origin.advanced(by: .milliseconds(2800)))
        h.coordinator.send(.shortcut(.openSearch))
        h.coordinator.send(.queryChanged("水分センサー"))
        await waitUntil { h.surface.latestState?.search?.results.first?.id == NoteID(rawValue: "n002") }
        let searchVer = try XCTUnwrap(h.surface.latestState?.search?.version)
        h.coordinator.send(.chooseResult(version: searchVer, id: try XCTUnwrap(NoteID(rawValue: "n002"))))
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n002"))

        // 1. Delayed activity: silent buffer observed at 2.5s but queued 800ms -> detectedEnd stamped at 3.3s.
        // Must clear the 2.8s barrier AND keep its full 3.000s budget (deadline = 6.3s)!
        let detectedAt1 = origin.advanced(by: .milliseconds(3300))
        h.clock.set(detectedAt1)
        let delayedActivityQuestion = DetectedQuestion(
            segment: TranscriptSegment(text: "月面図書館ではどんな工夫をしましたか？", range: Duration.zero..<Duration.seconds(2)),
            speechEnd: origin.advanced(by: .seconds(2)),
            detectedEnd: detectedAt1
        )
        await h.audio.emit(.questionEnd(delayedActivityQuestion), generation: 1)
        await waitUntil {
            let count = await h.transport.pendingMatchCount()
            return count == 1 && h.clock.activeSleeperCount == 1
        }

        // Valid ACP arrives at 6.299s (within 3.000s of 3.3s, well past 2.5s + 3.0s) and wins!
        h.clock.set(origin.advanced(by: .milliseconds(6299)))
        let sel1 = try makeSelection(matched: "n001", alternatives: ["n004"], confidence: 0.91)
        await h.transport.resolveMatch(at: 0, with: sel1)
        await waitUntil { h.coordinator.phase == .listening }
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n001"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .agy)

        // 2. Delayed delivery AFTER detection MUST still consume the 3.000s budget.
        let detectedAt2 = origin.advanced(by: .seconds(10))
        let deliveredAt2 = origin.advanced(by: .milliseconds(10_800)) // 800ms delivery delay
        h.clock.set(deliveredAt2)
        let delayedDeliveryQuestion = DetectedQuestion(
            segment: TranscriptSegment(text: "防塵カバーについて教えてください。", range: Duration.seconds(8)..<Duration.seconds(10)),
            speechEnd: origin.advanced(by: .milliseconds(9500)),
            detectedEnd: detectedAt2
        )
        await h.audio.emit(.questionEnd(delayedDeliveryQuestion), generation: 1)
        await waitUntil {
            let count = await h.transport.pendingMatchCount()
            return count == 2 && h.clock.activeSleeperCount == 1
        }

        // Deadline is detectedAt2 + 3.0s = 13.0s (NOT deliveredAt2 + 3.0s = 13.8s).
        h.clock.set(origin.advanced(by: .seconds(13)))
        h.clock.wakeDueSleepers()
        await waitUntil {
            if case .fallback = h.coordinator.phase {
                return h.surface.latestState?.content.display?.source == .local
            }
            return false
        }
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.coordinator.lastTimingRecord?.deadline, detectedAt2.advanced(by: .seconds(3)))

        // 3. Delivery delayed >= 3.0s after detection never sends ACP and falls back locally immediately.
        let detectedAt3 = origin.advanced(by: .seconds(20))
        h.clock.set(origin.advanced(by: .seconds(23)))
        await h.audio.emit(
            .questionEnd(makeDetectedQuestion(text: "砂嵐の日の対策は？", at: detectedAt3)),
            generation: 1
        )
        await waitUntil {
            if case .fallback(let tok) = h.coordinator.phase {
                return tok.question == 3 && h.surface.latestState?.content.display?.source == .local
            }
            return false
        }
        let requestCountAfterExpiredDelivery = await h.transport.receivedRequests.count
        XCTAssertEqual(requestCountAfterExpiredDelivery, 2)

        await h.coordinator.shutdown()
    }

    @MainActor
    func testM8HeldLocalRankingDoesNotBlockACPAndCachedFallbackAndLateRankingAndObsoleteSearchSkip() async throws {
        let origin = ContinuousClock().now
        let executor = ControllableWorkExecutor()
        let h = makeHarness(clockStart: origin, workExecutor: executor)
        h.coordinator.launch()
        await waitUntil { await h.store.currentCallCount == 1 }

        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // 1. Hold local ranking: ready ACP transport MUST receive the request BEFORE local ranking is released.
        executor.setHoldLocalRank(true)
        await h.audio.emit(
            .questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: origin)),
            generation: 1
        )
        await executor.waitUntilLocalRankEntered(count: 1)
        await waitUntil { await h.transport.pendingMatchCount() == 1 }

        // ACP wins cleanly while local ranking is still blocked!
        h.clock.advance(by: .milliseconds(500))
        let sel1 = try makeSelection(matched: "n001", alternatives: ["n004"], confidence: 0.92)
        await h.transport.resolveMatch(at: 0, with: sel1)
        await waitUntil { h.coordinator.phase == .listening }
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n001"))
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .agy)
        executor.setHoldLocalRank(false)

        // 2. Hold ACP instead (local ranking finishes immediately): verify immediate cached fallback at deadline D.
        let t2 = origin.advanced(by: .seconds(5))
        h.clock.set(t2)
        await h.audio.emit(
            .questionEnd(makeDetectedQuestion(text: "砂嵐の日に防塵カバーで機材をどう守りましたか？", at: t2)),
            generation: 1
        )
        await waitUntil {
            let count = await h.transport.pendingMatchCount()
            return count == 2 && h.clock.activeSleeperCount == 1
        }
        // Give local ranking time to populate cache before D.
        try await Task.sleep(nanoseconds: 20_000_000)

        h.clock.set(t2.advanced(by: .seconds(3)))
        h.clock.wakeDueSleepers()
        await waitUntil {
            if case .fallback(let tok) = h.coordinator.phase {
                return tok.question == 2 && h.surface.latestState?.content.display?.source == .local
            }
            return false
        }
        XCTAssertEqual(h.surface.latestState?.content.display?.id, NoteID(rawValue: "n004"))
        XCTAssertEqual(h.coordinator.lastTimingRecord?.publicationDelayedAfterDecision, false)

        // 3. Hold BOTH local ranking and ACP until D: local decision latches irrevocably at D,
        // late ACP is discarded, and local publishes when ranking finishes late.
        let t3 = origin.advanced(by: .seconds(15))
        h.clock.set(t3)
        executor.setHoldLocalRank(true)
        await h.audio.emit(
            .questionEnd(makeDetectedQuestion(text: "砂嵐の日の予備電源について教えてください。", at: t3)),
            generation: 1
        )
        await executor.waitUntilLocalRankEntered(count: 3)
        await waitUntil {
            let count = await h.transport.pendingMatchCount()
            return count == 3 && h.clock.activeSleeperCount == 1
        }

        h.clock.set(t3.advanced(by: .seconds(3)))
        h.clock.wakeDueSleepers()
        await waitUntil {
            if case .fallback(let tok) = h.coordinator.phase {
                return tok.question == 3
            }
            return false
        }

        // Late ACP after D cannot win.
        let lateSel = try makeSelection(matched: "n001", alternatives: [], confidence: 0.99)
        await h.transport.resolveMatch(at: 2, with: lateSel)
        await Task.yield()

        // Release late local ranking -> publishes local fallback with delayed flag.
        executor.setHoldLocalRank(false)
        await waitUntil {
            h.surface.latestState?.content.display?.id == NoteID(rawValue: "n004")
                && h.coordinator.lastTimingRecord?.token.question == 3
        }
        XCTAssertEqual(h.surface.latestState?.content.display?.source, .local)
        XCTAssertEqual(h.coordinator.lastTimingRecord?.publicationDelayedAfterDecision, true)

        // 4. Obsolete queued searches are skipped when newer queries arrive.
        executor.setHoldFirstSearch(true)
        h.coordinator.send(.shortcut(.openSearch))
        h.coordinator.send(.queryChanged("返却箱"))
        await executor.waitUntilSearchEntered()
        h.coordinator.send(.queryChanged("仕分け表"))
        h.coordinator.send(.queryChanged("水分センサー"))
        executor.releaseHeldSearch()

        await waitUntil {
            h.surface.latestState?.search?.query == "水分センサー"
                && h.surface.latestState?.search?.results.first?.id == NoteID(rawValue: "n002")
        }
        let log = executor.searchExecutionLog
        XCTAssertFalse(log.executed.contains("仕分け表"), "Obsolete intermediate search must be skipped")

        await h.coordinator.shutdown()
    }

    @MainActor
    func testM10SuspendedStoreGatesLiveIntakeSerializesDoubleImportRejectionAndQuit() async throws {
        let origin = ContinuousClock().now
        let h = makeHarness(suspendInitialLoad: true, clockStart: origin)
        h.coordinator.launch()
        await h.store.waitUntilCurrentEntered()

        // Start Interview Mode immediately while store.current() is still suspended.
        h.coordinator.send(.start)
        await waitUntil { await h.audio.startGenerations == [1] }

        // A live question arriving before initial load settles must be gated (no stuck rev-0 token).
        await h.audio.emit(
            .questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: origin)),
            generation: 1
        )
        await Task.yield()
        XCTAssertEqual(h.coordinator.phase, .listening)
        let requestsBeforeLoad = await h.transport.receivedRequests
        XCTAssertTrue(requestsBeforeLoad.isEmpty)

        // Trigger TWO import actions while store.current() is suspended:
        // Import 1 passes picker and suspends waiting for initial load; Import 2 MUST be rejected at admission!
        let url1 = URL(fileURLWithPath: "/tmp/fictional-import-1.md")
        let url2 = URL(fileURLWithPath: "/tmp/fictional-import-2.md")
        h.picker.markdownURLs = [url1, url2]
        let rejectedDiagnostic = StoredDiagnostic(
            severity: .error,
            code: .noNotes,
            line: 1,
            sectionLine: nil,
            message: "No usable notes."
        )
        await h.store.enqueueImport(.failure(NoteStoreError.rejected([rejectedDiagnostic])))

        h.coordinator.send(.importNotes)
        await waitUntil { h.picker.chooseMarkdownCount == 1 }
        // Give import 1 a turn to exit picker and suspend on initialLoadTask.
        await Task.yield()

        // Second import action while import 1 is awaiting initial load must NOT open picker or overwrite importTask.
        h.coordinator.send(.importNotes)
        await Task.yield()
        XCTAssertEqual(h.picker.chooseMarkdownCount, 1)

        // Release initial store load -> rev 1 installs first, then import 1 runs and surfaces rejection while preserving rev 1.
        await h.store.releaseCurrent()
        await waitUntil {
            h.surface.latestState?.importMessages.first?.contains("Import rejected") == true
        }
        let importedURLs = await h.store.importedURLs
        XCTAssertEqual(importedURLs, [url1])

        // After initial load settled, live questions are accepted on revision 1!
        let t1 = origin.advanced(by: .seconds(2))
        h.clock.set(t1)
        await h.audio.emit(
            .questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: t1)),
            generation: 1
        )
        await waitUntil { await h.transport.pendingMatchCount() == 1 }
        guard case .matching(let token) = h.coordinator.phase else {
            return XCTFail("Expected .matching on revision 1, got \(h.coordinator.phase)")
        }
        XCTAssertEqual(token.revision, 1)
        await h.coordinator.shutdown()

        // Quit while initial load and an admitted import are suspended: completes cleanly with no post-shutdown import.
        let h2 = makeHarness(suspendInitialLoad: true, clockStart: origin)
        h2.coordinator.launch()
        await h2.store.waitUntilCurrentEntered()
        h2.picker.markdownURLs = [url1]
        h2.coordinator.send(.importNotes)
        await waitUntil { h2.picker.chooseMarkdownCount == 1 }
        await Task.yield()

        await h2.coordinator.shutdown()
        await h2.store.releaseCurrent()
        await Task.yield()

        let postQuitImports = await h2.store.importedURLs
        XCTAssertTrue(postQuitImports.isEmpty, "Import awaiting initial load must not execute after quit")
        XCTAssertEqual(h2.surface.unbindCount, 1)
    }

    private final class HoldableTestACPChild: ACPChildProcess, @unchecked Sendable {
        let events: AsyncStream<ACPChildEvent>
        private let continuation: AsyncStream<ACPChildEvent>.Continuation
        private let lock = NSLock()
        private var decoder = ACPFrameDecoder()
        private var holdNextPrompt = true
        private var promptHoldEntered = false
        private var promptHoldReleased = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var promptWrites = 0
        private var cancelWrites = 0
        private var terminated = false

        init() {
            let (stream, cont) = AsyncStream<ACPChildEvent>.makeStream()
            self.events = stream
            self.continuation = cont
        }

        var promptWriteCount: Int {
            lock.withLock { promptWrites }
        }

        var cancelWriteCount: Int {
            lock.withLock { cancelWrites }
        }

        func waitUntilPromptWriteHeld() async {
            await withCheckedContinuation { cont in
                let ready: Bool = lock.withLock {
                    if promptHoldEntered { return true }
                    enteredWaiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }

        func releaseHeldPromptWrite() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                promptHoldReleased = true
                let list = releaseWaiters
                releaseWaiters.removeAll()
                return list
            }
            for cont in waiters { cont.resume() }
        }

        func write(_ data: Data, shouldSend: @escaping @Sendable () -> Bool) async throws {
            let isPrompt = String(data: data, encoding: .utf8)?.contains("\"session/prompt\"") == true
            if isPrompt {
                let shouldHold: Bool = lock.withLock {
                    guard holdNextPrompt else { return false }
                    holdNextPrompt = false
                    promptHoldEntered = true
                    return true
                }
                if shouldHold {
                    let entered: [CheckedContinuation<Void, Never>] = lock.withLock {
                        let list = enteredWaiters
                        enteredWaiters.removeAll()
                        return list
                    }
                    for cont in entered { cont.resume() }

                    await withCheckedContinuation { cont in
                        let alreadyOpen: Bool = lock.withLock {
                            if promptHoldReleased { return true }
                            releaseWaiters.append(cont)
                            return false
                        }
                        if alreadyOpen { cont.resume() }
                    }
                }
            }

            let frames: [ACPFrame] = try lock.withLock {
                if terminated {
                    throw MatchTransportError.processFailed
                }
                guard shouldSend() else {
                    throw CancellationError()
                }
                let newlyDecoded = (try? decoder.append(data)) ?? []
                for frame in newlyDecoded {
                    if case .request(_, let method, _) = frame, method == "session/prompt" {
                        promptWrites += 1
                    } else if case .notification(let method, _) = frame, method == "session/cancel" {
                        cancelWrites += 1
                    }
                }
                return newlyDecoded
            }

            for frame in frames {
                guard case .request(let id, let method, _) = frame else { continue }
                let idStr: String
                switch id {
                case .int(let n): idStr = "\(n)"
                case .string(let s): idStr = "\"\(s)\""
                }
                switch method {
                case "initialize":
                    continuation.yield(.stdout(Data("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"protocolVersion\":1}}\n".utf8)))
                case "session/new":
                    continuation.yield(.stdout(Data("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"sessionId\":\"sess-coord-m1\"}}\n".utf8)))
                case "session/set_model":
                    continuation.yield(.stdout(Data("{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"modelId\":\"gemini-helium-medium\"}}\n".utf8)))
                case "session/prompt":
                    let payload =
                        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-coord-m1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"matched_id\\\":\\\"n001\\\",\\\"alternatives\\\":[],\\\"confidence\\\":0.95}\"}}}}\n" +
                        "{\"jsonrpc\":\"2.0\",\"id\":\(idStr),\"result\":{\"stopReason\":\"end_turn\"}}\n"
                    continuation.yield(.stdout(Data(payload.utf8)))
                default:
                    break
                }
            }
        }

        func terminate() async {
            lock.withLock { terminated = true }
            continuation.finish()
        }
    }

    private final class HoldableTestACPChildFactory: ACPChildFactory, @unchecked Sendable {
        private let lock = NSLock()
        private var spawnedChildren: [HoldableTestACPChild] = []

        var spawnCount: Int {
            lock.withLock { spawnedChildren.count }
        }

        var firstChild: HoldableTestACPChild? {
            lock.withLock { spawnedChildren.first }
        }

        func resolveExecutable(preferredPath: String?) -> String? {
            preferredPath ?? "/usr/local/bin/agy"
        }

        func spawn(executablePath: String) throws -> ACPChildSpawnResult {
            let child = HoldableTestACPChild()
            lock.withLock { spawnedChildren.append(child) }
            return ACPChildSpawnResult(child: child, workingDirectoryPath: "/tmp/m1-coord-test")
        }
    }

    @MainActor
    func testM1DelayedSleeperPastDeadlineProducesZeroWritesAtFinalDispatch() async throws {
        let origin = ContinuousClock().now
        let factory = HoldableTestACPChildFactory()
        let acpClient = ACPClient(childFactory: factory)
        let audio = FakeAudioService()
        let store = FakeNoteStore(initialSnapshot: makeSnapshot(revision: 1, markdown: Self.revision1Markdown))
        let settings = FakeSettingsStore()
        let picker = FakeImportPicker()
        let surface = FakeOverlaySurface()
        let clock = ControlledMatchClock(start: origin)

        let coordinator = MatchCoordinator(
            transport: acpClient,
            audio: audio,
            store: store,
            settings: settings,
            picker: picker,
            surface: surface,
            clock: clock
        )

        coordinator.launch()
        await waitUntil { await store.currentCallCount == 1 && surface.latestState?.importMessages.isEmpty == false }

        coordinator.send(.start)
        await waitUntil {
            surface.latestState?.acpStatus == "agy ready (Helium Medium)"
        }
        let child = try XCTUnwrap(factory.firstChild)

        // Emit question at t0 (deadline D = t0 + 3s) and hold child stdin writer before final dispatch.
        await audio.emit(
            .questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: origin)),
            generation: 1
        )
        await child.waitUntilPromptWriteHeld()
        await waitUntil { clock.activeSleeperCount == 1 }

        // Advance coordinator clock past D WITHOUT waking the main-actor sleeper (delayed sleeper).
        clock.set(origin.advanced(by: .milliseconds(3100)))
        XCTAssertEqual(clock.activeSleeperCount, 1, "Sleeper must still be suspended before release")

        // Release writer: final dispatch guard checks coordinator clock and fences with zero writes!
        child.releaseHeldPromptWrite()

        // Wait for local fallback BEFORE the delayed sleeper ever runs.
        await waitUntil {
            surface.latestState?.content.display?.source == .local
        }
        XCTAssertEqual(child.promptWriteCount, 0, "Zero prompt writes allowed past D even before sleeper runs")
        XCTAssertEqual(child.cancelWriteCount, 0, "Zero cancel writes for a fenced unsent prompt")

        // Subsequent live question succeeds via agy on the SAME child incarnation.
        let t1 = origin.advanced(by: .seconds(10))
        clock.set(t1)
        await audio.emit(
            .questionEnd(makeDetectedQuestion(text: "月面図書館ではどんな工夫をしましたか？", at: t1)),
            generation: 1
        )
        await waitUntil {
            surface.latestState?.content.display?.source == .agy
                && surface.latestState?.content.display?.id == NoteID(rawValue: "n001")
        }
        XCTAssertEqual(factory.spawnCount, 1)
        XCTAssertEqual(child.promptWriteCount, 1)

        await coordinator.shutdown()
    }

    @MainActor
    func testM10SuspendedImportAndChooseCLIPickersAreStrictlySerialized() async throws {
        let origin = ContinuousClock().now
        let h = makeHarness(suspendInitialLoad: true, clockStart: origin)
        h.coordinator.launch()
        await h.store.waitUntilCurrentEntered()

        let importURL = URL(fileURLWithPath: "/tmp/fictional-m10-import.md")
        let cliURL1 = URL(fileURLWithPath: "/usr/local/bin/agy")
        let cliURL2 = URL(fileURLWithPath: "/opt/homebrew/bin/agy")
        let rev2 = makeSnapshot(revision: 2, markdown: Self.revision2Markdown)

        h.picker.markdownURLs = [importURL]
        h.picker.cliURLs = [cliURL1, cliURL2]
        await h.store.enqueueImport(.success(rev2))

        // 1. Start Import while initial store load is suspended: picker returns immediately,
        // then importTask suspends waiting on initialLoadTask.
        h.coordinator.send(.importNotes)
        await waitUntil { h.picker.chooseMarkdownCount == 1 }
        await Task.yield()

        // Choose CLI during suspended import wait MUST be rejected (serialized), not race with import's defer.
        h.coordinator.send(.chooseCLI)
        await Task.yield()
        XCTAssertEqual(h.picker.chooseCLICount, 0, "Choose CLI must not open while import is awaiting initial load")

        // Release initial store load -> import completes and installs revision 2.
        await h.store.releaseCurrent()
        await waitUntil {
            h.surface.latestState?.importMessages.first?.contains("revision 2") == true
        }
        XCTAssertEqual(h.picker.chooseCLICount, 0)

        // 2. Now Choose CLI opens and suspends inside the CLI picker: both Import and a second Choose CLI are rejected.
        h.picker.suspendCLI = true
        h.coordinator.send(.chooseCLI)
        await h.picker.waitUntilCLIEntered()
        XCTAssertEqual(h.picker.chooseCLICount, 1)

        h.coordinator.send(.importNotes)
        h.coordinator.send(.chooseCLI)
        await Task.yield()
        XCTAssertEqual(h.picker.chooseMarkdownCount, 1, "Import must not open while Choose CLI picker is active")
        XCTAssertEqual(h.picker.chooseCLICount, 1, "Second Choose CLI must not open while CLI picker is active")

        h.picker.releaseCLI()
        await waitUntil { h.settings.stored.cliPath == cliURL1.path }

        // 3. Suspend store.importFile after initial load has already settled -> Choose CLI stays blocked until import settles.
        let rev3 = makeSnapshot(revision: 3, markdown: Self.revision1Markdown)
        await h.store.setSuspendImport(true)
        await h.store.enqueueImport(.success(rev3))
        h.picker.markdownURLs = [importURL]

        h.coordinator.send(.importNotes)
        await h.store.waitUntilImportEntered()
        XCTAssertEqual(h.picker.chooseMarkdownCount, 2)

        h.coordinator.send(.chooseCLI)
        await Task.yield()
        XCTAssertEqual(h.picker.chooseCLICount, 1, "Choose CLI must not open while store.importFile is suspended")

        await h.store.releaseImport()
        await waitUntil {
            h.surface.latestState?.importMessages.first?.contains("revision 3") == true
        }

        // Once suspended import completes, Choose CLI is admitted again cleanly.
        h.coordinator.send(.chooseCLI)
        await waitUntil { h.settings.stored.cliPath == cliURL2.path }
        XCTAssertEqual(h.picker.chooseCLICount, 2)

        await h.coordinator.shutdown()
    }
}
