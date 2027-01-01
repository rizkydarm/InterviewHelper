import AppKit
import Foundation
import NoteCore
import Observation

@Observable
@MainActor
final class OverlayCoordinator: OverlaySurface {
    private(set) var isPanelVisible: Bool = false
    private(set) var state: OverlayState
    private(set) var displayedContent: OverlayContent
    private(set) var hotkeyErrors: [HotkeyError] = []
    private(set) var isBound: Bool = false

    @ObservationIgnored
    private let panelController: OverlayPanelController

    @ObservationIgnored
    private let hotkeys: any HotkeyService

    @ObservationIgnored
    private let searchController: ManualSearchController

    @ObservationIgnored
    private let fixtureNotes: [Note]

    @ObservationIgnored
    private var actionSink: (@MainActor (OverlayAction) -> Void)?

    @ObservationIgnored
    private var searchVersion: UInt64 = 0

    @ObservationIgnored
    private var hasAcknowledgedRecordingScope = false

    @ObservationIgnored
    private var wasSearchActive = false

    convenience init() {
        self.init(
            panelController: OverlayPanelController(),
            hotkeys: GlobalHotkeys(),
            searchController: ManualSearchController()
        )
    }

    convenience init(hotkeys: any HotkeyService) {
        self.init(
            panelController: OverlayPanelController(),
            hotkeys: hotkeys,
            searchController: ManualSearchController()
        )
    }

    convenience init(panelController: OverlayPanelController) {
        self.init(
            panelController: panelController,
            hotkeys: GlobalHotkeys(),
            searchController: ManualSearchController()
        )
    }

    init(
        panelController: OverlayPanelController,
        hotkeys: any HotkeyService,
        searchController: ManualSearchController? = nil,
        initialState: OverlayState = OverlayFixture.initialState(),
        fixtureNotes: [Note] = OverlayFixture.sampleNotes
    ) {
        self.panelController = panelController
        self.hotkeys = hotkeys
        self.searchController = searchController ?? ManualSearchController()
        self.state = initialState
        self.displayedContent = initialState.content
        self.fixtureNotes = fixtureNotes

        self.panelController.onVisibilityChange = { [weak self] isVisible in
            guard let self, self.isPanelVisible != isVisible else {
                return
            }
            self.isPanelVisible = isVisible
        }
        self.panelController.onAction = { [weak self] action in
            self?.send(action)
        }
        self.searchController.onAction = { [weak self] action in
            self?.send(action)
        }
        self.isPanelVisible = self.panelController.syncVisibility()
    }

    var isTranscriptVisible: Bool {
        state.isTranscriptVisible
    }

    var textSize: OverlayTextSize {
        state.textSize
    }

    var canToggleAnswer: Bool {
        state.content.hasFullAnswer
    }

    var isAnswerExpanded: Bool {
        state.content.isAnswerExpanded
    }

    var isSearchOpen: Bool {
        state.search != nil
    }

    var visibleCandidates: [Candidate] {
        state.content.visibleCandidates
    }

    var activeCandidateID: NoteID? {
        state.content.display?.id
    }

    var audioStatus: String? {
        state.audioStatus
    }

    var acpStatus: String? {
        state.acpStatus
    }

    var importMessages: [String] {
        state.importMessages
    }

    var transcriptionProvider: TranscriptionProviderKind {
        state.transcriptionProvider
    }

    var activeTranscriptionProvider: TranscriptionProviderKind? {
        state.activeTranscriptionProvider
    }

    var transcriptionFallbackReason: String? {
        state.transcriptionFallbackReason
    }

    var tinyASRModelStatus: String? {
        state.tinyASRModelStatus
    }

    var tinyASRDownloadProgress: Double? {
        state.tinyASRDownloadProgress
    }

    var tinyASRDownloadSizeBytes: Int64? {
        state.tinyASRDownloadSizeBytes
    }

    var tinyASRCanDelete: Bool {
        state.tinyASRCanDelete
    }

    var isNoHit: Bool {
        if case .empty(_, let noHit) = state.content {
            return noHit
        }
        return false
    }

    var recordingScopeExplanation: String {
        AudioPermission.systemAudio.prePromptExplanation
    }

    var audioRecoveryGuidance: String? {
        OverlayView.audioRecoveryGuidance(for: state.audioStatus)
    }

    var permissionRecoveryURL: URL? {
        OverlayView.permissionSettingsURL(for: state.audioStatus)
    }

    func requestStartWithRecordingDisclosure() {
        guard !state.isRunning else {
            return
        }
        if !hasAcknowledgedRecordingScope {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "System Audio Recording Scope"
            alert.informativeText = recordingScopeExplanation
            alert.addButton(withTitle: "Start Interview Mode")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn else {
                return
            }
            hasAcknowledgedRecordingScope = true
        }
        send(.start)
    }

    static func confirmScreenCaptureCompatibility() async -> Bool {
        guard !Task.isCancelled else { return false }
        let alert = NSAlert()
        alert.messageText = "Use ScreenCaptureKit for this interview?"
        alert.informativeText = AudioPermission.screenCaptureFallback.prePromptExplanation
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use ScreenCaptureKit")

        let parent: NSWindow
        let ownsParent: Bool
        if let window = NSApp.mainWindow, window.isVisible, window.attachedSheet == nil {
            parent = window
            ownsParent = false
        } else {
            parent = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            parent.isReleasedWhenClosed = false
            parent.title = "InterviewNoteHelper"
            parent.center()
            ownsParent = true
        }
        let sheet = alert.window
        NSApp.activate(ignoringOtherApps: true)
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            parent.makeKeyAndOrderFront(nil)
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: parent) { response in
                    if ownsParent { parent.orderOut(nil) }
                    continuation.resume(returning: response == .alertSecondButtonReturn)
                }
            }
        } onCancel: {
            Task { @MainActor in
                if parent.attachedSheet === sheet {
                    parent.endSheet(sheet, returnCode: .cancel)
                }
            }
        }
    }

    func openPermissionSettings() {
        guard let url = permissionRecoveryURL else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    var display: DisplayB {
        if let current = state.content.display {
            return current
        }
        return OverlayFixture.sample(includeTranscript: state.isTranscriptVisible)
    }

    // MARK: - OverlaySurface

    func bind(_ send: @escaping @MainActor (OverlayAction) -> Void) {
        hotkeys.unregister()
        actionSink = send
        isBound = true

        panelController.onAction = { [weak self] action in
            self?.send(action)
        }
        searchController.onAction = { [weak self] action in
            self?.send(action)
        }

        hotkeyErrors = hotkeys.register { [weak self] hotkeyAction in
            guard let self else {
                return
            }
            self.send(.shortcut(hotkeyAction))
        }
    }

    func render(_ state: OverlayState) {
        let previousState = self.state
        let isSearchActive = state.search != nil
        self.state = state

        if !wasSearchActive && isSearchActive {
            // Search just opened: capture the currently visible content once and hold it frozen.
            wasSearchActive = true
            displayedContent = previousState.content
        } else if wasSearchActive && isSearchActive {
            // Search remains active: preserve the content captured on open so edits or
            // visibility toggles never reveal a buffered match early.
        } else if wasSearchActive && !isSearchActive {
            // Search dismissed: always render the incoming state so resets
            // (Stop, revoke, note replacement) cannot be overwritten by buffered state.
            wasSearchActive = false
            displayedContent = state.content
            panelController.update(
                content: state.content,
                textSize: state.textSize,
                isRunning: state.isRunning,
                audioStatus: state.audioStatus,
                acpStatus: state.acpStatus,
                importMessages: state.importMessages
            )
        } else {
            displayedContent = state.content
            panelController.update(
                content: state.content,
                textSize: state.textSize,
                isRunning: state.isRunning,
                audioStatus: state.audioStatus,
                acpStatus: state.acpStatus,
                importMessages: state.importMessages
            )
        }

        searchController.update(
            search: state.search,
            textSize: state.textSize,
            relativeTo: panelController.panelFrame
        )
    }

    func showOverlay() {
        panelController.show(
            content: displayedContent,
            textSize: state.textSize,
            isRunning: state.isRunning,
            audioStatus: state.audioStatus,
            acpStatus: state.acpStatus,
            importMessages: state.importMessages
        )
        syncPanelVisibility()
    }

    func hideOverlay() {
        panelController.hide()
        syncPanelVisibility()
    }

    func toggleOverlay() {
        syncPanelVisibility()
        if isPanelVisible {
            hideOverlay()
        } else {
            showOverlay()
        }
    }

    func unbind() {
        hotkeys.unregister()
        hotkeyErrors = []
        searchController.close(restoreFocus: true)
        searchController.onAction = nil
        panelController.onAction = nil
        actionSink = nil
        isBound = false
    }

    // MARK: - Action Dispatch

    func send(_ action: OverlayAction) {
        if let actionSink {
            actionSink(action)
            return
        }
        applyFixtureAction(action)
    }

    func toggleTranscriptVisibility() {
        send(.setTranscriptVisible(!state.isTranscriptVisible))
    }

    func setTextSize(_ size: OverlayTextSize) {
        guard size != state.textSize else {
            return
        }
        send(.setTextSize(size))
    }

    func increaseTextSize() {
        guard let nextSize = state.textSize.larger else {
            return
        }
        send(.setTextSize(nextSize))
    }

    func decreaseTextSize() {
        guard let previousSize = state.textSize.smaller else {
            return
        }
        send(.setTextSize(previousSize))
    }

    func resetTextSize() {
        send(.setTextSize(.small))
    }

    func setTranscriptionProvider(_ provider: TranscriptionProviderKind) {
        guard provider != state.transcriptionProvider else {
            return
        }
        send(.setTranscriptionProvider(provider))
    }

    // MARK: - Standalone Fictional Fixture Reducer (pre-P1-06)

    private func applyFixtureAction(_ action: OverlayAction) {
        switch action {
        case .shortcut(let shortcut):
            applyShortcut(shortcut)
        case .setTranscriptVisible(let visible):
            let updatedContent = applyingTranscriptVisibility(visible, to: state.content)
            render(copyState(content: updatedContent, isTranscriptVisible: visible))
        case .setTextSize(let size):
            render(copyState(textSize: size))
        case .queryChanged(let query):
            searchVersion &+= 1
            let results = OverlayState.rankCandidates(query: query, in: fixtureNotes, limit: 10)
            let search = SearchState(version: searchVersion, query: query, results: results)
            render(copyState(search: .some(search)))
        case .chooseResult(let version, let id):
            guard let activeSearch = state.search,
                  version == activeSearch.version,
                  activeSearch.results.contains(where: { $0.id == id }) else {
                return
            }
            if let nextContent = contentSelecting(
                id: id,
                source: .manual,
                preservingCandidates: state.content.visibleCandidates
            ) {
                render(copyState(content: nextContent, search: .some(nil)))
            } else {
                render(copyState(search: .some(nil)))
            }
        case .setTranscriptionProvider(let provider):
            render(copyState(transcriptionProvider: provider))
        case .start, .retryWithApple, .stop, .importNotes, .chooseCLI, .resetCLI, .downloadTinyASRModel, .deleteTinyASRModel:
            break
        }
    }

    private func applyShortcut(_ shortcut: HotkeyAction) {
        switch shortcut {
        case .toggleOverlay:
            toggleOverlay()
        case .toggleAnswer:
            render(copyState(content: state.content.togglingAnswer()))
        case .openSearch:
            searchVersion &+= 1
            let initialResults = fixtureNotes.prefix(10).map { Candidate(id: $0.id, title: $0.title) }
            let search = SearchState(version: searchVersion, query: "", results: Array(initialResults))
            render(copyState(search: .some(search)))
        case .dismissSearch:
            render(copyState(search: .some(nil)))
        case .selectCandidate(let slot):
            guard let id = state.content.candidateID(at: slot) else {
                return
            }
            if let nextContent = contentSelecting(
                id: id,
                source: state.content.display?.source ?? .fixture,
                preservingCandidates: state.content.visibleCandidates
            ) {
                render(copyState(content: nextContent))
            }
        }
    }

    private func contentSelecting(
        id: NoteID,
        source: DisplaySource,
        preservingCandidates candidates: [Candidate]
    ) -> OverlayContent? {
        guard let note = fixtureNotes.first(where: { $0.id == id }) else {
            return nil
        }

        let transcript = state.isTranscriptVisible ? state.content.transcript ?? OverlayFixture.defaultTranscript : nil
        var nextCandidates = Array(candidates.prefix(3))
        if !nextCandidates.contains(where: { $0.id == id }) {
            nextCandidates.insert(Candidate(id: note.id, title: note.title), at: 0)
            nextCandidates = Array(nextCandidates.prefix(3))
        }

        let display = OverlayFixture.sampleDisplay(
            for: note,
            transcript: transcript,
            source: source,
            candidates: nextCandidates
        )
        // Always reset Display C to Display B on selection change.
        return .selected(display, fullAnswer: note.fullAnswer, expanded: false)
    }

    private func applyingTranscriptVisibility(_ visible: Bool, to content: OverlayContent) -> OverlayContent {
        let fallbackTranscript = visible ? OverlayFixture.defaultTranscript : nil
        switch content {
        case .empty(let existing, let noHit):
            return .empty(transcript: visible ? (existing ?? fallbackTranscript) : nil, noHit: noHit)
        case .selected(let display, let fullAnswer, let expanded):
            let updatedDisplay = DisplayB(
                id: display.id,
                title: display.title,
                transcript: visible ? (display.transcript ?? fallbackTranscript) : nil,
                rows: display.rows,
                source: display.source,
                candidates: display.candidates
            )
            return .selected(updatedDisplay, fullAnswer: fullAnswer, expanded: expanded)
        }
    }

    private func copyState(
        content: OverlayContent? = nil,
        search: SearchState?? = nil,
        isTranscriptVisible: Bool? = nil,
        textSize: OverlayTextSize? = nil,
        transcriptionProvider: TranscriptionProviderKind? = nil
    ) -> OverlayState {
        OverlayState(
            content: content ?? state.content,
            search: search ?? state.search,
            isRunning: state.isRunning,
            isTranscriptVisible: isTranscriptVisible ?? state.isTranscriptVisible,
            textSize: textSize ?? state.textSize,
            audioStatus: state.audioStatus,
            acpStatus: state.acpStatus,
            importMessages: state.importMessages,
            noteCount: state.noteCount,
            transcriptionProvider: transcriptionProvider ?? state.transcriptionProvider,
            activeTranscriptionProvider: state.activeTranscriptionProvider,
            transcriptionFallbackReason: state.transcriptionFallbackReason,
            tinyASRModelStatus: state.tinyASRModelStatus,
            tinyASRDownloadProgress: state.tinyASRDownloadProgress,
            tinyASRDownloadSizeBytes: state.tinyASRDownloadSizeBytes,
            tinyASRCanDelete: state.tinyASRCanDelete,
            tinyASRCanDownload: state.tinyASRCanDownload,
            canRetryWithApple: state.canRetryWithApple
        )
    }

    private func syncPanelVisibility() {
        let actualVisibility = panelController.syncVisibility()
        if isPanelVisible != actualVisibility {
            isPanelVisible = actualVisibility
        }
    }
}
