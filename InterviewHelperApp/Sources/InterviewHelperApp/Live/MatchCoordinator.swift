import Foundation
import NoteCore

@MainActor
final class MatchCoordinator {
    private let transport: any ACPTransport
    private let audio: any InterviewAudioService
    private let store: any NoteStore
    private let settings: any SettingsStore
    private let picker: any ImportPicker
    private let surface: any OverlaySurface
    private let clock: any MatchClock
    private let workExecutor: any LiveMatchWorkExecutor
    private let tinyASRModel: TinyASRModelProvisioning?
    private let history: InterviewHistory?
    private let agyConnection: AgyConnection?
    private var historyQuestion: UInt64?
    private var historyQuestionCount: UInt64 = 0
    var historyCLIPath: String? { currentSettings.cliPath }

    private let latestSearchVersion = LatestVersionTracker()

    private(set) var phase: MatchPhase = .idle
    private(set) var lastRenderedState: OverlayState = .empty
    private(set) var lastTimingRecord: MatchTimingRecord?

    private var isLaunched = false
    private var isInitialLoadSettled = false
    private var isShuttingDown = false
    private var isRunning = false
    private var automaticPhase: AutomaticMatchPhase = .idle

    private var currentSettings = AppSettings(
        isTranscriptVisible: true,
        textSize: .small,
        cliPath: nil
    )
    private var snapshot = NoteSnapshot(revision: 0, notes: [], diagnostics: [])
    private var importMessages: [String] = []

    private var interviewGeneration: UInt64 = 0
    private var acpGeneration: UInt64 = 0
    private var questionCounter: UInt64 = 0
    private var searchVersion: UInt64 = 0

    private var activeQuestion: ActiveQuestionState?
    private var questionBarrier: ContinuousClock.Instant?
    private var selectionState: LiveSelectionState?
    private var latestTranscript: String?
    private var isNoHit = false
    private var searchState: SearchState?

    private var latestAudioStatus: AudioStatus?
    private var latestACPStatus: ACPStatus?
    private var requestedProvider: TranscriptionProviderKind = .apple
    private var activeProvider: TranscriptionProviderKind?
    private var transcriptionReason: String?
    private var canRetryWithApple = false
    private var playbackQuiet = false

    private var modelStatus = "Checking model…"
    private var modelCanDelete = false
    private var modelProgress: Double?
    private var modelTask: Task<Void, Never>?
    private var modelOperationID: UInt64 = 0

    private enum ModalPickerCommand {
        case importNotes
        case chooseCLI
    }

    private var activePickerCommand: ModalPickerCommand?

    private var initialLoadTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var cliPickerTask: Task<Void, Never>?
    private var startupDispatchTask: Task<Void, Never>?
    private var acpStatusTask: Task<Void, Never>?
    private var audioEventTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var teardownTask: Task<Void, Never>?

    init(
        transport: any ACPTransport,
        audio: any InterviewAudioService,
        store: any NoteStore,
        settings: any SettingsStore,
        picker: any ImportPicker,
        surface: any OverlaySurface,
        clock: any MatchClock = SystemMatchClock(),
        workExecutor: any LiveMatchWorkExecutor = ConcurrentLiveMatchWorker(),
        tinyASRModel: TinyASRModelProvisioning? = nil,
        history: InterviewHistory? = nil,
        agyConnection: AgyConnection? = nil
    ) {
        self.transport = transport
        self.audio = audio
        self.store = store
        self.settings = settings
        self.picker = picker
        self.surface = surface
        self.clock = clock
        self.workExecutor = workExecutor
        self.tinyASRModel = tinyASRModel
        self.history = history
        self.agyConnection = agyConnection
    }

    func launch() {
        guard !isLaunched, !isShuttingDown else {
            return
        }
        isLaunched = true

        currentSettings = settings.load()
        if let tinyASRModel {
            runModelOperation {
                try await tinyASRModel.installer.recoverAbandonedStaging()
            }
        } else {
            modelStatus = TinyASRModelProvisioning.unavailableMessage
        }
        surface.bind { [weak self] action in
            self?.send(action)
        }
        renderCurrentState()

        initialLoadTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.loadInitialSnapshot()
        }
    }

    func send(_ action: OverlayAction) {
        guard !isShuttingDown else {
            return
        }

        switch action {
        case .shortcut(let shortcut):
            handleShortcut(shortcut)
        case .start:
            handleStart()
        case .retryWithApple:
            guard canRetryWithApple else { return }
            handleStart(providerOverride: .apple)
        case .stop:
            stopInterview(retainingAudioFailure: nil)
        case .importNotes:
            handleImportNotes()
        case .chooseCLI:
            handleChooseCLI()
        case .resetCLI:
            handleResetCLI()
        case .setTranscriptVisible(let visible):
            handleSetTranscriptVisible(visible)
        case .setTextSize(let size):
            handleSetTextSize(size)
        case .setTranscriptionProvider(let provider):
            handleSetTranscriptionProvider(provider)
        case .downloadTinyASRModel:
            handleDownloadTinyASRModel()
        case .deleteTinyASRModel:
            handleDeleteTinyASRModel()
        case .queryChanged(let query):
            handleQueryChanged(query)
        case .chooseResult(let version, let id):
            handleChooseResult(version: version, id: id)
        }
    }

    func shutdown() async {
        if isShuttingDown {
            await teardownTask?.value
            return
        }
        isShuttingDown = true
        history?.end()
        history?.cancelCleanup()

        let pendingModelOperation = modelTask
        pendingModelOperation?.cancel()
        activeProvider = nil
        transcriptionReason = nil
        canRetryWithApple = false
        invalidateActiveQuestion()
        let stopInterviewGen = nextInterviewGeneration()
        let stopACPGen = nextACPGeneration()

        initialLoadTask?.cancel()
        initialLoadTask = nil
        importTask?.cancel()
        importTask = nil
        cliPickerTask?.cancel()
        cliPickerTask = nil
        startupDispatchTask?.cancel()
        startupDispatchTask = nil
        acpStatusTask?.cancel()
        acpStatusTask = nil
        audioEventTask?.cancel()
        audioEventTask = nil
        searchTask?.cancel()
        searchTask = nil

        isRunning = false
        activePickerCommand = nil
        automaticPhase = .idle
        selectionState = nil
        latestTranscript = nil
        isNoHit = false
        _ = advanceSearchVersion()
        searchState = nil
        latestAudioStatus = nil
        latestACPStatus = nil

        renderCurrentState()
        surface.unbind()

        let previousTeardown = teardownTask
        let task = Task { [audio, transport] in
            await previousTeardown?.value
            async let audioStop: Void = audio.stop(generation: stopInterviewGen)
            async let acpStop: Void = transport.stop(generation: stopACPGen)
            _ = await (audioStop, acpStop)
            await pendingModelOperation?.value
        }
        teardownTask = task
        async let drain: Void? = history?.waitForDrain()
        await task.value
        _ = await drain
    }

    // MARK: - Initial Store Load

    private func loadInitialSnapshot() async {
        defer {
            if !isShuttingDown {
                isInitialLoadSettled = true
            }
            initialLoadTask = nil
        }

        do {
            let loaded = try await store.current()
            guard !Task.isCancelled, !isShuttingDown else {
                return
            }
            // Do not overwrite a newer import committed while initial load was in flight.
            if loaded.revision > snapshot.revision ||
                (snapshot.revision == 0 && snapshot.notes.isEmpty && !loaded.diagnostics.isEmpty) {
                if loaded.revision != snapshot.revision {
                    invalidateActiveQuestion()
                    if isRunning {
                        automaticPhase = .listening
                    }
                }
                snapshot = loaded
                importMessages = DisplayProjection.formatImportMessages(snapshot: loaded)
                refreshOpenSearchIfNeeded()
                renderCurrentState()
            }
        } catch let storeError as NoteStoreError {
            guard !Task.isCancelled, !isShuttingDown else {
                return
            }
            if snapshot.revision == 0 && snapshot.notes.isEmpty {
                importMessages = DisplayProjection.formatImportFailure(storeError)
                renderCurrentState()
            }
        } catch {
            guard !Task.isCancelled, !isShuttingDown else {
                return
            }
            if snapshot.revision == 0 && snapshot.notes.isEmpty {
                importMessages = ["Storage error: could not load local note store."]
                renderCurrentState()
            }
        }
    }

    // MARK: - Interview Lifecycle

    private func handleStart(providerOverride: TranscriptionProviderKind? = nil) {
        guard !isRunning, !isShuttingDown else {
            return
        }

        let provider = providerOverride ?? currentSettings.transcriptionProvider
        historyQuestion = nil
        historyQuestionCount = 0
        history?.beginInterview()
        requestedProvider = provider
        activeProvider = nil
        transcriptionReason = nil
        canRetryWithApple = false
        isRunning = true
        automaticPhase = .listening
        latestAudioStatus = .checking
        latestACPStatus = .starting
        renderCurrentState()
        surface.showOverlay()

        let acpGen = nextACPGeneration()
        let interviewGen = nextInterviewGeneration()
        let cliPath = currentSettings.cliPath

        startupDispatchTask?.cancel()
        acpStatusTask?.cancel()
        audioEventTask?.cancel()

        // Retire the previous generation before dispatching ACP, then start audio without waiting for ACP readiness.
        let priorTeardown = teardownTask
        startupDispatchTask = Task { @MainActor [weak self] in
            await priorTeardown?.value
            guard let self, !Task.isCancelled, self.interviewGeneration == interviewGen,
                  self.isRunning, !self.isShuttingDown else { return }
            let acpStream = await self.transport.start(generation: acpGen, cliPath: cliPath)
            if !Task.isCancelled &&
                self.acpGeneration == acpGen &&
                self.isRunning &&
                !self.isShuttingDown {
                self.consumeACPStream(acpStream, generation: acpGen)
            }

            if self.interviewGeneration == interviewGen &&
                self.isRunning &&
                !self.isShuttingDown {
                let audioStream = await self.audio.start(generation: interviewGen, provider: provider)
                if self.interviewGeneration == interviewGen &&
                    self.isRunning &&
                    !self.isShuttingDown {
                    self.consumeAudioStream(audioStream, generation: interviewGen)
                }
            }
        }
    }

    private func stopInterview(retainingAudioFailure failure: AudioFailure?) {
        let wasRunning = isRunning
        history?.end(interrupted: failure != nil)
        historyQuestion = nil
        invalidateActiveQuestion()

        let stopInterviewGen = nextInterviewGeneration()
        let stopACPGen = nextACPGeneration()

        startupDispatchTask?.cancel()
        startupDispatchTask = nil
        acpStatusTask?.cancel()
        acpStatusTask = nil
        audioEventTask?.cancel()
        audioEventTask = nil
        searchTask?.cancel()
        searchTask = nil

        isRunning = false
        automaticPhase = .idle
        selectionState = nil
        latestTranscript = nil
        isNoHit = false
        _ = advanceSearchVersion()
        searchState = nil
        if failure == nil {
            transcriptionReason = nil
            canRetryWithApple = false
        }
        activeProvider = nil
        latestAudioStatus = failure.map { .failed($0) }
        latestACPStatus = nil

        renderCurrentState()

        if wasRunning || failure != nil {
            let previousTeardown = teardownTask
            teardownTask = Task { [audio, transport] in
                await previousTeardown?.value
                async let audioStop: Void = audio.stop(generation: stopInterviewGen)
                async let acpStop: Void = transport.stop(generation: stopACPGen)
                _ = await (audioStop, acpStop)
            }
        }
    }

    private func restartACPOnly(cliPath: String?) {
        guard isRunning, !isShuttingDown else {
            return
        }
        let acpGen = nextACPGeneration()
        latestACPStatus = .starting
        acpStatusTask?.cancel()

        acpStatusTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let stream = await self.transport.restart(generation: acpGen, cliPath: cliPath)
            guard !Task.isCancelled,
                  self.acpGeneration == acpGen,
                  self.isRunning,
                  !self.isShuttingDown else {
                return
            }
            for await status in stream {
                guard !Task.isCancelled else {
                    break
                }
                self.handleACPStatus(status, generation: acpGen)
            }
        }
    }

    private func consumeACPStream(_ stream: AsyncStream<ACPStatus>, generation: UInt64) {
        acpStatusTask?.cancel()
        acpStatusTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            for await status in stream {
                guard !Task.isCancelled else {
                    break
                }
                self.handleACPStatus(status, generation: generation)
            }
        }
    }

    private func consumeAudioStream(_ stream: AsyncStream<AudioEvent>, generation: UInt64) {
        audioEventTask?.cancel()
        audioEventTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            for await event in stream {
                guard !Task.isCancelled else {
                    break
                }
                self.handleAudioEvent(event, generation: generation)
            }
        }
    }

    // MARK: - Stream Events

    private func handleACPStatus(_ status: ACPStatus, generation: UInt64) {
        guard generation == acpGeneration, isRunning, !isShuttingDown else {
            return
        }
        latestACPStatus = status
        agyConnection?.observeLiveStatus(status)
        renderCurrentState()
    }

    private func handleAudioEvent(_ event: AudioEvent, generation: UInt64) {
        guard generation == interviewGeneration, isRunning, !isShuttingDown else {
            return
        }

        switch event {
        case .status(let status):
            if status == .stopped {
                stopInterview(retainingAudioFailure: nil)
                return
            }
            if case .failed(let failure) = status {
                canRetryWithApple = requestedProvider == .tinyASR && activeProvider != .apple &&
                    failure.allowsAppleRetry
                if canRetryWithApple, transcriptionReason == nil {
                    transcriptionReason = "tinyASR stopped. Retry transcription or use manual search."
                }
                stopInterview(retainingAudioFailure: failure)
                return
            }
            switch status {
            case .listening, .listeningWithCoreAudio, .listeningWithScreenCaptureFallback:
                history?.start(provider: requestedProvider, selected: activeProvider)
            case .checking:
                playbackQuiet = false
            default:
                break
            }
            latestAudioStatus = status
            renderCurrentState()
        case .playbackQuiet(let quiet):
            playbackQuiet = quiet
            renderCurrentState()
        case .providerSelected(let provider, let reason):
            let selected: TranscriptionProviderKind = provider == .apple ? .apple : .tinyASR
            activeProvider = selected
            history?.selectProvider(selected)
            transcriptionReason = reason
            renderCurrentState()
        case .providerUnavailable(let reason):
            transcriptionReason = reason
            renderCurrentState()
        case .volatile(let segment):
            latestTranscript = segment.text
            renderCurrentState()
        case .final(let segment):
            history?.append(.segment(HistorySegment(segment)))
            latestTranscript = segment.text
            renderCurrentState()
        case .questionEnd(let detected):
            handleQuestionEnd(detected, interviewGeneration: generation)
        }
    }

    // MARK: - Question Detection & Matching Pipeline

    private func handleQuestionEnd(_ detected: DetectedQuestion, interviewGeneration generation: UInt64) {
        guard generation == interviewGeneration,
              isRunning,
              !isShuttingDown,
              isInitialLoadSettled else {
            return
        }

        // Discard queued questions detected at or before the latest swap / manual choice barrier.
        if let barrier = questionBarrier, detected.detectedEnd <= barrier {
            return
        }

        // Invalidate previous pending decision BEFORE replacing the active token or canceling tasks.
        invalidateActiveQuestion()

        questionCounter &+= 1
        historyQuestion = nil
        if let history, history.activeID != nil,
           let question = HistoryQuestion(number: historyQuestionCount + 1, segment: HistorySegment(detected.segment)) {
            historyQuestionCount = question.number
            historyQuestion = question.number
            history.append(.question(question))
        }
        let capturedRevision = snapshot.revision
        let capturedNotes = snapshot.notes
        let token = MatchToken(
            interview: generation,
            question: questionCounter,
            revision: capturedRevision
        )
        let deadline = detected.detectedEnd.advanced(by: MatchDecision.liveDeadlineDuration)

        latestTranscript = detected.segment.text
        selectionState = nil
        isNoHit = false
        automaticPhase = .matching(token)

        var state = ActiveQuestionState(
            token: token,
            segment: detected.segment,
            speechEnd: detected.speechEnd,
            detectedEnd: detected.detectedEnd,
            deadline: deadline
        )

        // Start local ranking concurrently off the main actor on its own executor and cache privately.
        state.localRankTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let ranked = await self.workExecutor.rankLocal(
                query: detected.segment.text,
                in: capturedNotes,
                limit: 3
            )
            guard !Task.isCancelled else {
                return
            }
            self.handleLocalRankCompleted(ranked.map(\.id), for: token)
        }

        activeQuestion = state
        renderCurrentState()

        // Never send an already expired attempt.
        if clock.now >= deadline {
            handleMatchEvent(.expiry, for: token)
            return
        }

        // Arm independent monotonic deadline sleeper (re-arms on early wake).
        let deadlineTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            while !Task.isCancelled {
                let now = self.clock.now
                if now >= deadline {
                    self.handleMatchEvent(.expiry, for: token)
                    return
                }
                do {
                    try await self.clock.sleep(until: deadline)
                } catch {
                    return
                }
            }
        }

        // Prepare outbound MatchRequest independently of local ranking/search and invoke ACP transport.
        let acpTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let prepared = await self.workExecutor.prepareRequest(
                transcript: detected.segment.text,
                notes: capturedNotes
            )
            guard !Task.isCancelled else {
                return
            }
            guard let current = self.activeQuestion,
                  current.token == token,
                  current.decision == .pending,
                  self.isRunning,
                  !self.isShuttingDown,
                  self.interviewGeneration == token.interview,
                  self.snapshot.revision == capturedRevision else {
                return
            }

            // Re-check monotonic deadline before dispatching I/O.
            if self.clock.now >= deadline {
                self.handleMatchEvent(.expiry, for: token)
                return
            }

            guard let request = prepared else {
                // Blank transcript, no explicit Q entries, or duplicate IDs -> immediate local fallback.
                self.handleMatchEvent(.failed, for: token)
                return
            }

            let allowedIDs = request.allowedIDs
            let clock = self.clock
            do {
                let selection = try await self.transport.match(request, canDispatch: {
                    clock.now < deadline
                })
                guard !Task.isCancelled else {
                    return
                }
                guard Self.isValidSelection(selection, allowedIDs: allowedIDs) else {
                    self.handleMatchEvent(.failed, for: token)
                    return
                }
                self.handleMatchEvent(.validated(selection), for: token)
            } catch is CancellationError {
                // Cancellation from supersession, manual override, import, or stop is discard only.
                return
            } catch {
                guard !Task.isCancelled else {
                    return
                }
                self.handleMatchEvent(.failed, for: token)
            }
        }

        // Attach task handles if still active and pending.
        if var current = activeQuestion, current.token == token, current.decision == .pending {
            current.deadlineTask = deadlineTask
            current.acpTask = acpTask
            activeQuestion = current
        } else {
            deadlineTask.cancel()
            acpTask.cancel()
        }
    }

    private func handleMatchEvent(_ event: MatchEvent, for token: MatchToken) {
        guard !isShuttingDown,
              isRunning,
              interviewGeneration == token.interview,
              snapshot.revision == token.revision,
              var current = activeQuestion,
              current.token == token,
              current.decision == .pending else {
            return
        }

        let now = clock.now
        let nextDecision = current.decision.applying(
            event,
            token: token,
            active: current.token,
            now: now,
            deadline: current.deadline
        )

        guard nextDecision != current.decision else {
            return
        }

        // Close decision exactly once BEFORE canceling losers.
        current.decision = nextDecision
        current.decidedAt = now
        activeQuestion = current

        switch nextDecision {
        case .pending:
            return
        case .discarded:
            current.cancelTasks(includeLocalRank: true)
            activeQuestion = nil
            return
        case .agy(let selection):
            current.cancelTasks(includeLocalRank: true)
            activeQuestion = nil
            commitACPWinner(selection, context: current, decidedAt: now)
        case .local:
            current.cancelTasks(includeLocalRank: false)
            automaticPhase = .fallback(token)

            if let cached = current.cachedLocalRank {
                current.localPublished = true
                activeQuestion = current
                commitLocalFallback(
                    rankedIDs: cached,
                    context: current,
                    decidedAt: now,
                    delayed: false
                )
            } else {
                // Local ranking still underway: latch local irrevocably; publish as soon as it finishes.
                activeQuestion = current
                renderCurrentState()
            }
        }
    }

    private func handleLocalRankCompleted(_ rankedIDs: [NoteID], for token: MatchToken) {
        guard !isShuttingDown,
              isRunning,
              interviewGeneration == token.interview,
              snapshot.revision == token.revision,
              var current = activeQuestion,
              current.token == token else {
            return
        }

        current.cachedLocalRank = rankedIDs
        current.localRankTask = nil

        if current.decision == .local && !current.localPublished {
            current.localPublished = true
            activeQuestion = current
            let decidedAt = current.decidedAt ?? clock.now
            commitLocalFallback(
                rankedIDs: rankedIDs,
                context: current,
                decidedAt: decidedAt,
                delayed: true
            )
        } else {
            activeQuestion = current
        }
    }

    private func commitACPWinner(
        _ selection: MatchSelection,
        context: ActiveQuestionState,
        decidedAt: ContinuousClock.Instant
    ) {
        guard snapshot.revision == context.token.revision,
              snapshot.notes.contains(where: { $0.id == selection.matchedID }) else {
            // Re-checked revision/snapshot guard failed -> fail closed without cross-revision ID lookup.
            automaticPhase = isRunning ? .listening : .idle
            renderCurrentState()
            return
        }

        recordHistoryMatch(.agy, noteID: selection.matchedID)
        let orderedIDs = [selection.matchedID] + selection.alternatives
        selectionState = LiveSelectionState(
            revision: snapshot.revision,
            selectedID: selection.matchedID,
            candidateIDs: Array(orderedIDs.prefix(3)),
            source: .agy,
            expanded: false,
            isManualAuthoritative: false
        )
        isNoHit = false
        automaticPhase = .listening
        renderCurrentState()

        lastTimingRecord = MatchTimingRecord(
            token: context.token,
            speechEnd: context.speechEnd,
            detectedEnd: context.detectedEnd,
            deadline: context.deadline,
            decidedAt: decidedAt,
            publishedAt: clock.now,
            publicationDelayedAfterDecision: false
        )
    }

    private func commitLocalFallback(
        rankedIDs: [NoteID],
        context: ActiveQuestionState,
        decidedAt: ContinuousClock.Instant,
        delayed: Bool
    ) {
        guard snapshot.revision == context.token.revision else {
            return
        }

        let validIDs = Set(snapshot.notes.map(\.id))
        let topIDs = Array(rankedIDs.filter { validIDs.contains($0) }.prefix(3))

        recordHistoryMatch(.local, noteID: topIDs.first)
        if let primaryID = topIDs.first {
            selectionState = LiveSelectionState(
                revision: snapshot.revision,
                selectedID: primaryID,
                candidateIDs: topIDs,
                source: .local,
                expanded: false,
                isManualAuthoritative: false
            )
            isNoHit = false
        } else {
            selectionState = nil
            isNoHit = true
        }

        automaticPhase = .fallback(context.token)
        renderCurrentState()

        lastTimingRecord = MatchTimingRecord(
            token: context.token,
            speechEnd: context.speechEnd,
            detectedEnd: context.detectedEnd,
            deadline: context.deadline,
            decidedAt: decidedAt,
            publishedAt: clock.now,
            publicationDelayedAfterDecision: delayed
        )
    }

    private func invalidateActiveQuestion() {
        guard var current = activeQuestion else {
            return
        }
        if current.decision == .pending {
            current.decision = current.decision.applying(
                .invalidate,
                token: current.token,
                active: current.token,
                now: clock.now,
                deadline: current.deadline
            )
        }
        activeQuestion = nil
        current.cancelTasks(includeLocalRank: true)
    }

    private func recordHistoryMatch(_ method: HistoryMatchMethod, noteID: NoteID?) {
        guard let history, history.activeID != nil else { return }
        history.append(.match(HistoryMatch(
            questionNumber: historyQuestion,
            question: nil,
            method: noteID == nil ? .noHit : method,
            noteID: noteID,
            noteRevision: snapshot.revision,
            elapsedMicros: history.elapsedMicros
        )))
    }

    // MARK: - Shortcuts & Manual Search

    private func handleShortcut(_ shortcut: HotkeyAction) {
        switch shortcut {
        case .toggleOverlay:
            surface.toggleOverlay()
        case .toggleAnswer:
            // Ignore overlay answer commands while search has focus.
            guard searchState == nil else {
                return
            }
            handleToggleAnswer()
        case .openSearch:
            handleOpenSearch()
        case .dismissSearch:
            handleDismissSearch()
        case .selectCandidate(let slot):
            // Ignore overlay slot commands while search has focus.
            guard searchState == nil else {
                return
            }
            handleSelectCandidate(slot: slot)
        }
    }

    private func handleToggleAnswer() {
        guard var current = selectionState,
              current.revision == snapshot.revision,
              let note = snapshot.notes.first(where: { $0.id == current.selectedID }),
              DisplayProjection.normalizedNonEmpty(note.fullAnswer) != nil else {
            return
        }
        current.expanded.toggle()
        selectionState = current
        renderCurrentState()
    }

    private func handleSelectCandidate(slot: Int) {
        guard slot >= 1, slot <= 3,
              let current = selectionState,
              current.revision == snapshot.revision else {
            return
        }

        let resolvedIDs = DisplayProjection.resolveCandidateIDs(
            current.candidateIDs,
            primaryID: current.selectedID,
            in: snapshot
        )
        let index = slot - 1
        guard index < resolvedIDs.count else {
            return
        }

        let chosenID = resolvedIDs[index]
        invalidateActiveQuestion()
        questionBarrier = clock.now
        automaticPhase = isRunning ? .listening : .idle
        isNoHit = false

        recordHistoryMatch(.manual, noteID: chosenID)
        let didChangeSelection = chosenID != current.selectedID
        selectionState = LiveSelectionState(
            revision: snapshot.revision,
            selectedID: chosenID,
            candidateIDs: resolvedIDs,
            source: .manual,
            expanded: didChangeSelection ? false : current.expanded,
            isManualAuthoritative: true
        )
        renderCurrentState()
    }

    private func handleOpenSearch() {
        let version = advanceSearchVersion()
        searchTask?.cancel()
        searchTask = nil
        searchState = SearchState(version: version, query: "", results: [])
        renderCurrentState()
    }

    private func handleQueryChanged(_ query: String) {
        guard searchState != nil else {
            return
        }

        let version = advanceSearchVersion()
        searchTask?.cancel()
        searchTask = nil

        // Clear stale rows immediately on every edit.
        searchState = SearchState(version: version, query: query, results: [])
        renderCurrentState()

        let capturedNotes = snapshot.notes
        let capturedRevision = snapshot.revision
        guard !capturedNotes.isEmpty,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let versionTracker = latestSearchVersion
        searchTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            guard let results = await self.workExecutor.rankSearchCandidates(
                query: query,
                in: capturedNotes,
                version: version,
                isCurrent: { versionTracker.matches($0) }
            ) else {
                return
            }
            guard !Task.isCancelled,
                  !self.isShuttingDown,
                  let currentSearch = self.searchState,
                  currentSearch.version == version,
                  self.snapshot.revision == capturedRevision else {
                return
            }
            self.searchState = SearchState(version: version, query: query, results: results)
            self.renderCurrentState()
        }
    }

    private func handleChooseResult(version: UInt64, id: NoteID) {
        guard let currentSearch = searchState,
              currentSearch.version == version,
              currentSearch.results.contains(where: { $0.id == id }),
              snapshot.notes.contains(where: { $0.id == id }) else {
            return
        }

        _ = advanceSearchVersion()
        searchTask?.cancel()
        searchTask = nil
        searchState = nil

        // Invalidate pending automatic work BEFORE publishing manual selection.
        if activeQuestion == nil && selectionState == nil { historyQuestion = nil }
        invalidateActiveQuestion()
        questionBarrier = clock.now
        automaticPhase = isRunning ? .listening : .idle
        isNoHit = false
        recordHistoryMatch(.manual, noteID: id)
        selectionState = LiveSelectionState(
            revision: snapshot.revision,
            selectedID: id,
            candidateIDs: [id],
            source: .manual,
            expanded: false,
            isManualAuthoritative: true
        )
        renderCurrentState()
    }

    private func handleDismissSearch() {
        guard searchState != nil else {
            return
        }
        _ = advanceSearchVersion()
        searchTask?.cancel()
        searchTask = nil
        searchState = nil
        renderCurrentState()
    }

    private func refreshOpenSearchIfNeeded() {
        guard let currentSearch = searchState else {
            return
        }
        handleQueryChanged(currentSearch.query)
    }

    // MARK: - Import & Preferences

    private func handleImportNotes() {
        guard activePickerCommand == nil, !isShuttingDown else {
            return
        }
        // Serialize Import and Choose CLI across picker, initial-load wait, and store commit so
        // mixed pickers can never race, clear each other's flag, or replace task handles.
        activePickerCommand = .importNotes

        importTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                if self.activePickerCommand == .importNotes {
                    self.activePickerCommand = nil
                }
                self.importTask = nil
            }

            let selectedURL = await self.picker.chooseMarkdown()

            guard !Task.isCancelled, !self.isShuttingDown, let url = selectedURL else {
                return
            }

            // Serialize behind initial store load if still running.
            if let loadTask = self.initialLoadTask {
                await loadTask.value
            }
            guard !Task.isCancelled, !self.isShuttingDown else {
                return
            }

            do {
                let committed = try await self.store.importFile(url)
                guard !Task.isCancelled, !self.isShuttingDown else {
                    return
                }
                self.applyCommittedImport(committed)
            } catch let storeError as NoteStoreError {
                guard !Task.isCancelled, !self.isShuttingDown else {
                    return
                }
                // Failed import changes diagnostics only.
                self.importMessages = DisplayProjection.formatImportFailure(storeError)
                self.renderCurrentState()
            } catch {
                guard !Task.isCancelled, !self.isShuttingDown else {
                    return
                }
                self.importMessages = ["Import failed: unexpected error while loading notes. Previous notes kept."]
                self.renderCurrentState()
            }
        }
    }

    private func applyCommittedImport(_ committed: NoteSnapshot) {
        // In one main-actor turn: retire active token, install snapshot, clear transient state.
        invalidateActiveQuestion()
        historyQuestion = nil
        questionBarrier = clock.now

        snapshot = committed
        _ = advanceSearchVersion()
        searchTask?.cancel()
        searchTask = nil
        searchState = nil

        latestTranscript = nil
        selectionState = nil
        isNoHit = false
        importMessages = DisplayProjection.formatImportMessages(snapshot: committed)
        automaticPhase = isRunning ? .listening : .idle

        if isRunning {
            restartACPOnly(cliPath: currentSettings.cliPath)
        }
        renderCurrentState()
    }

    private func handleChooseCLI() {
        guard activePickerCommand == nil, !isShuttingDown else {
            return
        }
        activePickerCommand = .chooseCLI

        cliPickerTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            defer {
                if self.activePickerCommand == .chooseCLI {
                    self.activePickerCommand = nil
                }
                self.cliPickerTask = nil
            }
            let selectedURL = await self.picker.chooseCLI()

            guard !Task.isCancelled, !self.isShuttingDown, let url = selectedURL else {
                return
            }
            guard let validatedPath = DefaultsSettingsStore.validatedCLIPath(url.path) else {
                return
            }
            self.applyCLIPathChange(validatedPath)
        }
    }

    private func handleResetCLI() {
        guard currentSettings.cliPath != nil else {
            return
        }
        applyCLIPathChange(nil)
    }

    private func applyCLIPathChange(_ newPath: String?) {
        guard currentSettings.cliPath != newPath else {
            return
        }

        currentSettings = AppSettings(
            isTranscriptVisible: currentSettings.isTranscriptVisible,
            textSize: currentSettings.textSize,
            cliPath: newPath,
            transcriptionProvider: currentSettings.transcriptionProvider
        )
        settings.save(currentSettings)
        agyConnection?.check(cliPath: newPath)

        if isRunning {
            // Retire pending ACP attempt by committing local fallback, then restart ACP.
            if let current = activeQuestion, current.decision == .pending {
                handleMatchEvent(.failed, for: current.token)
            }
            restartACPOnly(cliPath: newPath)
        }
        renderCurrentState()
    }

    private func handleSetTranscriptVisible(_ visible: Bool) {
        guard currentSettings.isTranscriptVisible != visible else {
            return
        }
        currentSettings = AppSettings(
            isTranscriptVisible: visible,
            textSize: currentSettings.textSize,
            cliPath: currentSettings.cliPath,
            transcriptionProvider: currentSettings.transcriptionProvider
        )
        settings.save(currentSettings)
        renderCurrentState()
    }

    private func handleSetTextSize(_ size: OverlayTextSize) {
        guard currentSettings.textSize != size else {
            return
        }
        currentSettings = AppSettings(
            isTranscriptVisible: currentSettings.isTranscriptVisible,
            textSize: size,
            cliPath: currentSettings.cliPath,
            transcriptionProvider: currentSettings.transcriptionProvider
        )
        settings.save(currentSettings)
        renderCurrentState()
    }

    private func handleSetTranscriptionProvider(_ provider: TranscriptionProviderKind) {
        guard currentSettings.transcriptionProvider != provider else {
            return
        }
        currentSettings = AppSettings(
            isTranscriptVisible: currentSettings.isTranscriptVisible,
            textSize: currentSettings.textSize,
            cliPath: currentSettings.cliPath,
            transcriptionProvider: provider
        )
        settings.save(currentSettings)
        renderCurrentState()
    }

    private func handleDownloadTinyASRModel() {
        guard let tinyASRModel, modelTask == nil, !isRunning else { return }
        modelStatus = "Downloading model…"
        modelProgress = 0
        let operationID = modelOperationID &+ 1
        runModelOperation { [weak self] in
            try await tinyASRModel.installAssets(for: TinyASRModelProvisioning.localeIdentifier) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.modelOperationID == operationID,
                          let progress = self.modelProgress, let fraction, !self.isShuttingDown else { return }
                    self.modelProgress = max(progress, min(fraction, 1))
                    if fraction >= 1 {
                        self.modelStatus = "Verifying model…"
                    }
                    self.renderCurrentState()
                }
            }
        }
    }

    private func handleDeleteTinyASRModel() {
        guard let tinyASRModel, modelTask == nil, !isRunning, modelCanDelete else { return }
        modelStatus = "Removing model…"
        runModelOperation {
            try await tinyASRModel.installer.deleteActiveModel()
        }
    }

    private func runModelOperation(_ operation: @escaping @MainActor () async throws -> Void) {
        guard let tinyASRModel else { return }
        modelOperationID &+= 1
        let previousTeardown = teardownTask
        modelTask = Task { [weak self] in
            await previousTeardown?.value
            guard let self, !Task.isCancelled else { return }
            let errorMessage: String?
            do {
                if self.isRunning && self.requestedProvider == .tinyASR {
                    throw TinyASRModelInstallerError.modelInUse
                }
                try await operation()
                errorMessage = nil
            } catch let error as TinyASRModelInstallerError {
                errorMessage = error.userFacingMessage
            } catch {
                errorMessage = "Could not access the local tinyASR model. Check disk permissions and retry."
            }

            guard !Task.isCancelled else { return }
            let provider = TinyASRSTTProvider(assetLocator: tinyASRModel)
            let readiness = await provider.readiness(for: TinyASRModelProvisioning.localeIdentifier)
            let hasModel = await tinyASRModel.installer.activePointer() != nil
            guard !Task.isCancelled, !self.isShuttingDown else { return }

            let readinessMessage: String
            switch readiness {
            case .ready:
                readinessMessage = "Ready for offline use"
            case .assetsInvalid(let reason):
                readinessMessage = reason
            default:
                readinessMessage = "Not downloaded"
            }
            self.modelCanDelete = hasModel
            self.modelStatus = [errorMessage, readinessMessage].compactMap { $0 }.joined(separator: " ")
            self.modelProgress = nil
            self.modelTask = nil
            self.renderCurrentState()
        }
        renderCurrentState()
    }

    // MARK: - Projection & Rendering

    private func renderCurrentState() {
        phase = computedPhase()

        let content = DisplayProjection.projectContent(
            selection: selectionState,
            transcript: latestTranscript,
            isTranscriptVisible: currentSettings.isTranscriptVisible,
            noHit: isNoHit,
            snapshot: snapshot
        )

        var audioStatus = DisplayProjection.formatAudioStatus(latestAudioStatus)
        if playbackQuiet, let status = audioStatus, isRunning {
            audioStatus = status + " — check playback and recording access"
        }
        let state = OverlayState(
            content: content,
            search: searchState,
            isRunning: isRunning,
            isTranscriptVisible: currentSettings.isTranscriptVisible,
            textSize: currentSettings.textSize,
            audioStatus: audioStatus,
            acpStatus: DisplayProjection.formatACPStatus(latestACPStatus),
            importMessages: importMessages,
            noteCount: snapshot.notes.count,
            transcriptionProvider: currentSettings.transcriptionProvider,
            activeTranscriptionProvider: activeProvider,
            transcriptionFallbackReason: transcriptionReason,
            tinyASRModelStatus: modelStatus,
            tinyASRDownloadProgress: modelProgress,
            tinyASRDownloadSizeBytes: tinyASRModel?.manifest.totalDownloadBytes,
            tinyASRCanDelete: modelCanDelete && modelTask == nil && !isRunning,
            tinyASRCanDownload: tinyASRModel != nil && modelTask == nil && !isRunning,
            canRetryWithApple: canRetryWithApple
        )
        lastRenderedState = state
        surface.render(state)
    }

    private func computedPhase() -> MatchPhase {
        if searchState != nil {
            return .manual
        }
        switch automaticPhase {
        case .idle:
            return .idle
        case .listening:
            return .listening
        case .matching(let token):
            return .matching(token)
        case .fallback(let token):
            return .fallback(token)
        }
    }

    // MARK: - Helpers

    private func advanceSearchVersion() -> UInt64 {
        searchVersion &+= 1
        latestSearchVersion.set(searchVersion)
        return searchVersion
    }

    private func nextInterviewGeneration() -> UInt64 {
        interviewGeneration &+= 1
        return interviewGeneration
    }

    private func nextACPGeneration() -> UInt64 {
        acpGeneration &+= 1
        return acpGeneration
    }

    private static func isValidSelection(
        _ selection: MatchSelection,
        allowedIDs: Set<NoteID>
    ) -> Bool {
        guard allowedIDs.contains(selection.matchedID),
              selection.alternatives.count <= 2,
              selection.confidence.isFinite,
              selection.confidence >= 0.0,
              selection.confidence <= 1.0 else {
            return false
        }

        var seen: Set<NoteID> = [selection.matchedID]
        for alt in selection.alternatives {
            guard allowedIDs.contains(alt), seen.insert(alt).inserted else {
                return false
            }
        }
        return true
    }
}
