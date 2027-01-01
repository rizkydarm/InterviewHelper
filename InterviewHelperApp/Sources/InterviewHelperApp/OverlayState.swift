import Foundation
import NoteCore

enum OverlayContent: Sendable, Equatable {
    case empty(transcript: String?, noHit: Bool)
    case selected(DisplayB, fullAnswer: String?, expanded: Bool)

    var display: DisplayB? {
        switch self {
        case .empty:
            return nil
        case .selected(let display, _, _):
            return display
        }
    }

    var transcript: String? {
        switch self {
        case .empty(let transcript, _):
            return transcript
        case .selected(let display, _, _):
            return display.transcript
        }
    }

    var hasFullAnswer: Bool {
        guard case .selected(_, let fullAnswer, _) = self,
              let fullAnswer,
              !fullAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return true
    }

    var isAnswerExpanded: Bool {
        guard case .selected(_, _, let expanded) = self else {
            return false
        }
        return expanded && hasFullAnswer
    }

    var visibleCandidates: [Candidate] {
        guard case .selected(let display, _, _) = self else {
            return []
        }
        return Array(display.candidates.prefix(3))
    }

    func candidateID(at slot: Int) -> NoteID? {
        guard slot >= 1, slot <= 3 else {
            return nil
        }
        let candidates = visibleCandidates
        let index = slot - 1
        guard index < candidates.count else {
            return nil
        }
        return candidates[index].id
    }

    func togglingAnswer() -> OverlayContent {
        switch self {
        case .empty:
            return self
        case .selected(let display, let fullAnswer, let expanded):
            guard let fullAnswer,
                  !fullAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .selected(display, fullAnswer: nil, expanded: false)
            }
            return .selected(display, fullAnswer: fullAnswer, expanded: !expanded)
        }
    }
}

struct SearchState: Sendable, Equatable {
    let version: UInt64
    let query: String
    let results: [Candidate]
}

struct OverlayState: Sendable, Equatable {
    let content: OverlayContent
    let search: SearchState?
    let isRunning: Bool
    let isTranscriptVisible: Bool
    let textSize: OverlayTextSize
    let audioStatus: String?
    let acpStatus: String?
    let importMessages: [String]
    let noteCount: Int
    let transcriptionProvider: TranscriptionProviderKind
    let activeTranscriptionProvider: TranscriptionProviderKind?
    let transcriptionFallbackReason: String?
    let tinyASRModelStatus: String?
    let tinyASRDownloadProgress: Double?
    let tinyASRDownloadSizeBytes: Int64?
    let tinyASRCanDelete: Bool
    let tinyASRCanDownload: Bool
    let canRetryWithApple: Bool

    init(
        content: OverlayContent,
        search: SearchState?,
        isRunning: Bool,
        isTranscriptVisible: Bool,
        textSize: OverlayTextSize,
        audioStatus: String?,
        acpStatus: String?,
        importMessages: [String],
        noteCount: Int = 0,
        transcriptionProvider: TranscriptionProviderKind = .apple,
        activeTranscriptionProvider: TranscriptionProviderKind? = nil,
        transcriptionFallbackReason: String? = nil,
        tinyASRModelStatus: String? = nil,
        tinyASRDownloadProgress: Double? = nil,
        tinyASRDownloadSizeBytes: Int64? = nil,
        tinyASRCanDelete: Bool = false,
        tinyASRCanDownload: Bool = false,
        canRetryWithApple: Bool = false
    ) {
        self.content = content
        self.search = search
        self.isRunning = isRunning
        self.isTranscriptVisible = isTranscriptVisible
        self.textSize = textSize
        self.audioStatus = audioStatus
        self.acpStatus = acpStatus
        self.importMessages = importMessages
        self.noteCount = noteCount
        self.transcriptionProvider = transcriptionProvider
        self.activeTranscriptionProvider = activeTranscriptionProvider
        self.transcriptionFallbackReason = transcriptionFallbackReason
        self.tinyASRModelStatus = tinyASRModelStatus
        self.tinyASRDownloadProgress = tinyASRDownloadProgress
        self.tinyASRDownloadSizeBytes = tinyASRDownloadSizeBytes
        self.tinyASRCanDelete = tinyASRCanDelete
        self.tinyASRCanDownload = tinyASRCanDownload
        self.canRetryWithApple = canRetryWithApple
    }

    static let empty = OverlayState(
        content: .empty(transcript: nil, noHit: false),
        search: nil,
        isRunning: false,
        isTranscriptVisible: true,
        textSize: .small,
        audioStatus: nil,
        acpStatus: nil,
        importMessages: []
    )

    static func rankCandidates(
        query: String,
        in notes: [Note],
        limit: Int = 10
    ) -> [Candidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else {
            return []
        }

        let ranked = KeywordMatcher.rank(trimmed, in: notes, limit: limit)
        var byID: [NoteID: Note] = [:]
        byID.reserveCapacity(notes.count)
        for note in notes {
            byID[note.id] = note
        }

        return ranked.compactMap { entry in
            guard let note = byID[entry.id] else {
                return nil
            }
            return Candidate(id: note.id, title: note.title)
        }
    }
}

enum HotkeyAction: Sendable, Hashable {
    case toggleOverlay, toggleAnswer, openSearch, dismissSearch
    case selectCandidate(Int)

    var displayShortcut: String {
        switch self {
        case .toggleOverlay:
            return "⌃⌥⌘O"
        case .toggleAnswer:
            return "⌃⌥⌘A"
        case .openSearch:
            return "⌃⌥⌘F"
        case .dismissSearch:
            return "Esc"
        case .selectCandidate(let slot):
            return "⌃⌥⌘\(slot)"
        }
    }

    var menuDescription: String {
        switch self {
        case .toggleOverlay:
            return "Show/Hide Overlay"
        case .toggleAnswer:
            return "Toggle Full Answer"
        case .openSearch:
            return "Search Notes"
        case .dismissSearch:
            return "Dismiss Search"
        case .selectCandidate(let slot):
            return "Select Candidate \(slot)"
        }
    }
}

enum OverlayAction: Sendable, Equatable {
    case shortcut(HotkeyAction), start, stop, importNotes, chooseCLI, resetCLI
    case setTranscriptVisible(Bool), setTextSize(OverlayTextSize)
    case setTranscriptionProvider(TranscriptionProviderKind)
    case retryWithApple
    case downloadTinyASRModel, deleteTinyASRModel
    case queryChanged(String), chooseResult(version: UInt64, id: NoteID)
}

enum HotkeyError: Error, Sendable, Equatable {
    case collision(HotkeyAction), failed(HotkeyAction)

    var action: HotkeyAction {
        switch self {
        case .collision(let action), .failed(let action):
            return action
        }
    }

    var quietMessage: String {
        switch self {
        case .collision(let action):
            return "\(action.displayShortcut) in use — use menu for \(action.menuDescription)"
        case .failed(let action):
            return "\(action.displayShortcut) unavailable — use menu for \(action.menuDescription)"
        }
    }
}

@MainActor
protocol HotkeyService: AnyObject {
    func register(_ send: @escaping @MainActor (HotkeyAction) -> Void) -> [HotkeyError]
    func unregister()
}

@MainActor
protocol OverlaySurface: AnyObject {
    func bind(_ send: @escaping @MainActor (OverlayAction) -> Void)
    func render(_ state: OverlayState)
    func showOverlay()
    func hideOverlay()
    func toggleOverlay()
    func unbind()
}
