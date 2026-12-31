import XCTest
@testable import InterviewHelperApp
import NoteCore

@MainActor
private final class FakeHotkeyService: HotkeyService {
    var errorsToReturn: [HotkeyError] = []
    private(set) var registerCount = 0
    private(set) var unregisterCount = 0
    private(set) var lastSend: (@MainActor (HotkeyAction) -> Void)?

    func register(_ send: @escaping @MainActor (HotkeyAction) -> Void) -> [HotkeyError] {
        registerCount += 1
        lastSend = send
        return errorsToReturn
    }

    func unregister() {
        unregisterCount += 1
        lastSend = nil
    }

    func simulate(_ action: HotkeyAction) {
        lastSend?(action)
    }
}

final class OverlayStateTests: XCTestCase {
    private func makeSampleNotes() -> [Note] {
        OverlayFixture.sampleNotes
    }

    private func makeDisplay(
        id: String,
        title: String,
        candidates: [Candidate],
        transcript: String? = "テスト質問",
        source: DisplaySource = .fixture
    ) -> DisplayB {
        let noteID = NoteID(rawValue: id)!
        return DisplayB(
            id: noteID,
            title: title,
            transcript: transcript,
            rows: [DisplayRow(number: 1, keyword: "キーワード", starter: "開始フレーズ…")],
            source: source,
            candidates: candidates
        )
    }

    func testDisplayBCToggleWithPresentAnswer() {
        let display = makeDisplay(id: "n001", title: "月面図書館での工夫", candidates: [])
        let initial = OverlayContent.selected(display, fullAnswer: "返却箱に柔らかいふたを付けました。", expanded: false)

        XCTAssertTrue(initial.hasFullAnswer)
        XCTAssertFalse(initial.isAnswerExpanded)

        let expanded = initial.togglingAnswer()
        XCTAssertTrue(expanded.isAnswerExpanded)

        let collapsed = expanded.togglingAnswer()
        XCTAssertFalse(collapsed.isAnswerExpanded)
    }

    func testDisplayBCToggleDisabledWhenAnswerAbsentOrBlank() {
        let display = makeDisplay(id: "n004", title: "銀河郵便の配達改善", candidates: [])

        let absent = OverlayContent.selected(display, fullAnswer: nil, expanded: false)
        XCTAssertFalse(absent.hasFullAnswer)
        XCTAssertFalse(absent.togglingAnswer().isAnswerExpanded)

        let blank = OverlayContent.selected(display, fullAnswer: "   \n  ", expanded: true)
        XCTAssertFalse(blank.hasFullAnswer)
        XCTAssertFalse(blank.isAnswerExpanded)
        XCTAssertFalse(blank.togglingAnswer().isAnswerExpanded)
    }

    func testCandidateSelectionBounds() {
        let c1 = Candidate(id: NoteID(rawValue: "n001")!, title: "First")
        let c2 = Candidate(id: NoteID(rawValue: "n002")!, title: "Second")
        let c3 = Candidate(id: NoteID(rawValue: "n003")!, title: "Third")
        let c4 = Candidate(id: NoteID(rawValue: "n004")!, title: "Fourth")

        let display = makeDisplay(id: "n001", title: "First", candidates: [c1, c2, c3, c4])
        let content = OverlayContent.selected(display, fullAnswer: "Answer", expanded: false)

        XCTAssertEqual(content.visibleCandidates.count, 3)
        XCTAssertEqual(content.candidateID(at: 1), c1.id)
        XCTAssertEqual(content.candidateID(at: 2), c2.id)
        XCTAssertEqual(content.candidateID(at: 3), c3.id)
        XCTAssertNil(content.candidateID(at: 0))
        XCTAssertNil(content.candidateID(at: 4))
        XCTAssertNil(content.candidateID(at: -1))

        let twoDisplay = makeDisplay(id: "n001", title: "First", candidates: [c1, c2])
        let twoContent = OverlayContent.selected(twoDisplay, fullAnswer: "Answer", expanded: false)
        XCTAssertEqual(twoContent.candidateID(at: 2), c2.id)
        XCTAssertNil(twoContent.candidateID(at: 3))
    }

    func testSearchRankingGlueIncludesMissingQNote() {
        let notes = makeSampleNotes()
        // 軌道植物園の自動化 has no Q: field in OverlayFixture.sampleMarkdown.
        let missingQResults = OverlayState.rankCandidates(query: "水分センサー", in: notes, limit: 5)
        XCTAssertFalse(missingQResults.isEmpty)
        XCTAssertEqual(missingQResults.first?.title, "軌道植物園の自動化")

        XCTAssertTrue(OverlayState.rankCandidates(query: "   ", in: notes, limit: 5).isEmpty)
        XCTAssertTrue(OverlayState.rankCandidates(query: "防塵", in: notes, limit: 0).isEmpty)

        let titleResults = OverlayState.rankCandidates(query: "銀河郵便", in: notes, limit: 3)
        XCTAssertEqual(titleResults.first?.title, "銀河郵便の配達改善")
    }

    @MainActor
    func testCoordinatorStandaloneTransitionsAndSelectionResetsToB() {
        let hotkeys = FakeHotkeyService()
        let coordinator = OverlayCoordinator(
            panelController: OverlayPanelController(),
            hotkeys: hotkeys
        )

        XCTAssertEqual(coordinator.textSize, .small)
        XCTAssertTrue(coordinator.isTranscriptVisible)
        XCTAssertTrue(coordinator.canToggleAnswer)
        XCTAssertFalse(coordinator.isAnswerExpanded)

        // Toggle B -> C
        coordinator.send(.shortcut(.toggleAnswer))
        XCTAssertTrue(coordinator.isAnswerExpanded)

        // Selecting another candidate resets C -> B
        let secondCandidate = coordinator.visibleCandidates[1]
        coordinator.send(.shortcut(.selectCandidate(2)))
        XCTAssertEqual(coordinator.activeCandidateID, secondCandidate.id)
        XCTAssertFalse(coordinator.isAnswerExpanded)

        // Out-of-bounds candidate slot ignored
        coordinator.send(.shortcut(.selectCandidate(4)))
        XCTAssertEqual(coordinator.activeCandidateID, secondCandidate.id)

        // Transcript toggle updates state and rendered display
        coordinator.toggleTranscriptVisibility()
        XCTAssertFalse(coordinator.isTranscriptVisible)
        XCTAssertNil(coordinator.state.content.transcript)

        // Text size bounds
        coordinator.setTextSize(.extraLarge)
        XCTAssertEqual(coordinator.textSize, .extraLarge)
        coordinator.increaseTextSize()
        XCTAssertEqual(coordinator.textSize, .extraLarge)
        coordinator.setTextSize(.extraSmall)
        coordinator.decreaseTextSize()
        XCTAssertEqual(coordinator.textSize, .extraSmall)
    }

    @MainActor
    func testCoordinatorManualSearchAuthoritativeAndBindLifecycle() {
        let hotkeys = FakeHotkeyService()
        hotkeys.errorsToReturn = [.collision(.openSearch)]
        let coordinator = OverlayCoordinator(
            panelController: OverlayPanelController(),
            hotkeys: hotkeys
        )

        var received: [OverlayAction] = []
        coordinator.bind { action in
            received.append(action)
        }

        XCTAssertTrue(coordinator.isBound)
        XCTAssertEqual(hotkeys.registerCount, 1)
        XCTAssertEqual(coordinator.hotkeyErrors, [.collision(.openSearch)])

        // Successful chord still forwards
        hotkeys.simulate(.toggleAnswer)
        XCTAssertEqual(received, [.shortcut(.toggleAnswer)])

        // Rendering never feeds settings back to actionSink
        let rendered = OverlayState(
            content: .empty(transcript: "聞こえましたか", noHit: true),
            search: nil,
            isRunning: true,
            isTranscriptVisible: true,
            textSize: .large,
            audioStatus: nil,
            acpStatus: nil,
            importMessages: []
        )
        coordinator.render(rendered)
        XCTAssertEqual(coordinator.state, rendered)
        XCTAssertFalse(coordinator.isPanelVisible)
        XCTAssertEqual(received.count, 1)

        // Unbind cleans up hotkeys and errors
        coordinator.unbind()
        XCTAssertFalse(coordinator.isBound)
        XCTAssertEqual(hotkeys.unregisterCount, 2)
        XCTAssertTrue(coordinator.hotkeyErrors.isEmpty)
    }

    @MainActor
    func testManualSelectionUsesManualSourceAndDismissesSearch() {
        let hotkeys = FakeHotkeyService()
        let coordinator = OverlayCoordinator(
            panelController: OverlayPanelController(),
            hotkeys: hotkeys
        )

        coordinator.send(.shortcut(.openSearch))
        XCTAssertTrue(coordinator.isSearchOpen)

        coordinator.send(.queryChanged("水分センサー"))
        let version = coordinator.state.search!.version
        let result = coordinator.state.search!.results.first!
        XCTAssertEqual(result.title, "軌道植物園の自動化")

        coordinator.send(.chooseResult(version: version, id: result.id))
        XCTAssertFalse(coordinator.isSearchOpen)
        XCTAssertEqual(coordinator.state.content.display?.id, result.id)
        XCTAssertEqual(coordinator.state.content.display?.source, .manual)
    }

    func testGlobalHotkeyBindingsExcludeEscapeAndAreUnique() {
        let bindings = GlobalHotkeys.bindings
        XCTAssertEqual(bindings.count, 6)

        let ids = Set(bindings.map { $0.id })
        let actions = Set(bindings.map { $0.action })
        let keyCodes = Set(bindings.map { $0.keyCode })

        XCTAssertEqual(ids.count, 6)
        XCTAssertEqual(actions.count, 6)
        XCTAssertEqual(keyCodes.count, 6)
        XCTAssertFalse(actions.contains(.dismissSearch))
    }

    // MARK: - M9 Status, Recovery Guidance & Diagnostics

    @MainActor
    func testEmptyHeadlineNeverSaysListeningAfterStopOrDenial() {
        let stoppedHeadline = OverlayView.emptyHeadline(
            isRunning: false,
            noHit: false,
            audioStatus: nil
        )
        XCTAssertFalse(stoppedHeadline.localizedCaseInsensitiveContains("listening"))

        let deniedText = AudioStatus.failed(.denied(.systemAudio)).userFacingSummary
        let deniedHeadline = OverlayView.emptyHeadline(
            isRunning: true,
            noHit: false,
            audioStatus: deniedText
        )
        XCTAssertFalse(deniedHeadline.localizedCaseInsensitiveContains("listening"))
        XCTAssertEqual(deniedHeadline, deniedText)

        let speechDeniedText = AudioStatus.failed(.denied(.speech)).userFacingSummary
        let speechDeniedHeadline = OverlayView.emptyHeadline(
            isRunning: false,
            noHit: false,
            audioStatus: speechDeniedText
        )
        XCTAssertFalse(speechDeniedHeadline.localizedCaseInsensitiveContains("listening"))

        let assetHeadline = OverlayView.emptyHeadline(
            isRunning: true,
            noHit: false,
            audioStatus: AudioStatus.downloading(fraction: 0.42).userFacingSummary
        )
        XCTAssertTrue(assetHeadline.contains("42%"))
        XCTAssertFalse(assetHeadline.localizedCaseInsensitiveContains("listening"))

        let noHitHeadline = OverlayView.emptyHeadline(
            isRunning: true,
            noHit: true,
            audioStatus: AudioStatus.listening.userFacingSummary
        )
        XCTAssertEqual(noHitHeadline, "No matching note")

        let listeningHeadline = OverlayView.emptyHeadline(
            isRunning: true,
            noHit: false,
            audioStatus: AudioStatus.listening.userFacingSummary
        )
        XCTAssertEqual(listeningHeadline, "Listening for question")
    }

    @MainActor
    func testCoordinatorExposesDiagnosticsAndPermissionRecovery() {
        let coordinator = OverlayCoordinator(
            panelController: OverlayPanelController(),
            hotkeys: FakeHotkeyService()
        )
        let rendered = OverlayState(
            content: .empty(transcript: "テスト", noHit: true),
            search: nil,
            isRunning: false,
            isTranscriptVisible: true,
            textSize: .small,
            audioStatus: AudioStatus.failed(.denied(.systemAudio)).userFacingSummary,
            acpStatus: "agy offline — local matching active",
            importMessages: [
                "Loaded 2 notes (1 with Q) — revision 1",
                "WARNING [missingQuestion] line 10: Note has no Q line."
            ]
        )
        coordinator.render(rendered)

        XCTAssertEqual(coordinator.audioStatus, rendered.audioStatus)
        XCTAssertEqual(coordinator.acpStatus, "agy offline — local matching active")
        XCTAssertEqual(coordinator.importMessages.count, 2)
        XCTAssertTrue(coordinator.isNoHit)
        XCTAssertNotNil(coordinator.permissionRecoveryURL)
        XCTAssertTrue(
            coordinator.audioRecoveryGuidance?.contains("System Settings") ?? false
        )
        XCTAssertTrue(
            coordinator.recordingScopeExplanation.contains("other apps")
        )
        XCTAssertTrue(
            coordinator.recordingScopeExplanation.contains("never uses your microphone")
        )
    }

    // MARK: - M13 Stale Search Row & Hold Behind Search

    @MainActor
    func testManualSearchModelCapturesVersionPerRow() {
        let model = ManualSearchModel()
        let firstID = NoteID(rawValue: "n001")!
        let firstCandidate = Candidate(id: firstID, title: "Alpha")
        model.update(
            with: SearchState(version: 1, query: "al", results: [firstCandidate]),
            textSize: .small
        )
        let capturedOldRow = model.resultRows[0]
        XCTAssertEqual(capturedOldRow.version, 1)

        // New query returns the same NoteID under version 2.
        model.update(
            with: SearchState(version: 2, query: "alpha", results: [firstCandidate]),
            textSize: .small
        )
        let newRow = model.resultRows[0]
        XCTAssertEqual(newRow.version, 2)
        XCTAssertEqual(capturedOldRow.version, 1)
        XCTAssertNotEqual(capturedOldRow.id, newRow.id)
    }

    @MainActor
    func testCoordinatorRejectsStaleSearchSelectionWithRecurringID() {
        let coordinator = OverlayCoordinator(
            panelController: OverlayPanelController(),
            hotkeys: FakeHotkeyService()
        )
        coordinator.send(.shortcut(.openSearch))
        coordinator.send(.queryChanged("月面"))
        let staleVersion = coordinator.state.search!.version
        let recurringID = coordinator.state.search!.results.first!.id

        coordinator.send(.queryChanged("月面図書館"))
        let currentVersion = coordinator.state.search!.version
        XCTAssertNotEqual(staleVersion, currentVersion)
        XCTAssertTrue(coordinator.state.search!.results.contains(where: { $0.id == recurringID }))

        // Click retained row from staleVersion: must be rejected and leave search open.
        coordinator.send(.chooseResult(version: staleVersion, id: recurringID))
        XCTAssertTrue(coordinator.isSearchOpen)

        // Click current row: accepted and closes search.
        coordinator.send(.chooseResult(version: currentVersion, id: recurringID))
        XCTAssertFalse(coordinator.isSearchOpen)
    }

    @MainActor
    func testCoordinatorHoldsAutomaticOutcomeBehindSearchAndRevealsOnDismiss() {
        let coordinator = OverlayCoordinator(
            panelController: OverlayPanelController(),
            hotkeys: FakeHotkeyService()
        )
        let initialDisplay = makeDisplay(id: "n001", title: "Initial", candidates: [])
        let midDisplay = makeDisplay(id: "n002", title: "MidQuestion", candidates: [])
        let initialContent = OverlayContent.selected(initialDisplay, fullAnswer: nil, expanded: false)
        let midContent = OverlayContent.selected(midDisplay, fullAnswer: nil, expanded: false)

        coordinator.render(
            OverlayState(
                content: initialContent,
                search: nil,
                isRunning: true,
                isTranscriptVisible: true,
                textSize: .small,
                audioStatus: AudioStatus.listening.userFacingSummary,
                acpStatus: nil,
                importMessages: []
            )
        )
        XCTAssertEqual(coordinator.displayedContent.display?.id, NoteID(rawValue: "n001"))

        // Open search; panel stays on initialContent.
        coordinator.render(
            OverlayState(
                content: initialContent,
                search: SearchState(version: 1, query: "", results: []),
                isRunning: true,
                isTranscriptVisible: true,
                textSize: .small,
                audioStatus: AudioStatus.listening.userFacingSummary,
                acpStatus: nil,
                importMessages: []
            )
        )

        // Automatic outcome B arrives while search is open: held behind search.
        coordinator.render(
            OverlayState(
                content: midContent,
                search: SearchState(version: 1, query: "", results: []),
                isRunning: true,
                isTranscriptVisible: true,
                textSize: .small,
                audioStatus: AudioStatus.listening.userFacingSummary,
                acpStatus: nil,
                importMessages: []
            )
        )
        XCTAssertEqual(coordinator.displayedContent.display?.id, NoteID(rawValue: "n001"))

        // Edit the query while search stays open: A must survive (B must not leak from previousState).
        coordinator.render(
            OverlayState(
                content: midContent,
                search: SearchState(version: 2, query: "m", results: [Candidate(id: midDisplay.id, title: midDisplay.title)]),
                isRunning: true,
                isTranscriptVisible: true,
                textSize: .small,
                audioStatus: AudioStatus.listening.userFacingSummary,
                acpStatus: nil,
                importMessages: []
            )
        )
        XCTAssertEqual(coordinator.displayedContent.display?.id, NoteID(rawValue: "n001"))

        // Hide and show the overlay while search remains open: A must still survive.
        coordinator.hideOverlay()
        coordinator.showOverlay()
        XCTAssertEqual(coordinator.displayedContent.display?.id, NoteID(rawValue: "n001"))

        // Dismiss without choosing: newest outcome B is revealed.
        coordinator.render(
            OverlayState(
                content: midContent,
                search: nil,
                isRunning: true,
                isTranscriptVisible: true,
                textSize: .small,
                audioStatus: AudioStatus.listening.userFacingSummary,
                acpStatus: nil,
                importMessages: []
            )
        )
        XCTAssertEqual(coordinator.displayedContent.display?.id, NoteID(rawValue: "n002"))
    }

    @MainActor
    func testCoordinatorRendersResetStateWhenSearchClosesOnStopRevokeOrReplace() {
        let listening = AudioStatus.listening.userFacingSummary
        let denied = AudioStatus.failed(.denied(.systemAudio)).userFacingSummary
        let replaceMessage = "Loaded 1 note (1 with Q) — revision 2"
        let bufferedDisplay = makeDisplay(id: "n002", title: "BufferedMatch", candidates: [])
        let bufferedContent = OverlayContent.selected(bufferedDisplay, fullAnswer: nil, expanded: false)

        let cases: [(name: String, isRunning: Bool, audioStatus: String?, importMessages: [String])] = [
            ("stop", false, nil, []),
            ("revoke", false, denied, []),
            ("replace", true, listening, [replaceMessage])
        ]

        for reset in cases {
            let coordinator = OverlayCoordinator(
                panelController: OverlayPanelController(),
                hotkeys: FakeHotkeyService()
            )
            // Start with an empty panel.
            coordinator.render(
                OverlayState(
                    content: .empty(transcript: nil, noHit: false),
                    search: nil,
                    isRunning: true,
                    isTranscriptVisible: true,
                    textSize: .small,
                    audioStatus: listening,
                    acpStatus: nil,
                    importMessages: []
                )
            )
            XCTAssertNil(coordinator.displayedContent.display, reset.name)

            // Open search while panel is empty.
            coordinator.render(
                OverlayState(
                    content: .empty(transcript: nil, noHit: false),
                    search: SearchState(version: 1, query: "", results: []),
                    isRunning: true,
                    isTranscriptVisible: true,
                    textSize: .small,
                    audioStatus: listening,
                    acpStatus: nil,
                    importMessages: []
                )
            )

            // Buffer a match behind the open search.
            coordinator.render(
                OverlayState(
                    content: bufferedContent,
                    search: SearchState(version: 2, query: "b", results: [Candidate(id: bufferedDisplay.id, title: bufferedDisplay.title)]),
                    isRunning: true,
                    isTranscriptVisible: true,
                    textSize: .small,
                    audioStatus: listening,
                    acpStatus: nil,
                    importMessages: []
                )
            )
            XCTAssertNil(coordinator.displayedContent.display, reset.name)

            // Reset closes search with empty content and updated status.
            coordinator.render(
                OverlayState(
                    content: .empty(transcript: nil, noHit: false),
                    search: nil,
                    isRunning: reset.isRunning,
                    isTranscriptVisible: true,
                    textSize: .small,
                    audioStatus: reset.audioStatus,
                    acpStatus: nil,
                    importMessages: reset.importMessages
                )
            )
            XCTAssertFalse(coordinator.isSearchOpen, reset.name)
            XCTAssertNil(coordinator.displayedContent.display, reset.name)
            XCTAssertEqual(coordinator.state.isRunning, reset.isRunning, reset.name)
            XCTAssertEqual(coordinator.audioStatus, reset.audioStatus, reset.name)
            XCTAssertEqual(coordinator.importMessages, reset.importMessages, reset.name)
            if reset.name == "stop" || reset.name == "revoke" {
                let headline = OverlayView.emptyHeadline(
                    isRunning: coordinator.state.isRunning,
                    noHit: coordinator.isNoHit,
                    audioStatus: coordinator.audioStatus
                )
                XCTAssertFalse(headline.localizedCaseInsensitiveContains("listening"), reset.name)
            }
        }
    }
}
