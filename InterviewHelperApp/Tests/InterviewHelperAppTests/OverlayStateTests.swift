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
}
