import AppKit
import SwiftUI

struct OverlayMenuContent: View {
    let coordinator: OverlayCoordinator

    private var textSizeBinding: Binding<OverlayTextSize> {
        Binding(
            get: { coordinator.textSize },
            set: { newValue in
                coordinator.setTextSize(newValue)
            }
        )
    }

    var body: some View {
        Button("Start Interview Mode") {
            coordinator.send(.start)
        }
        .disabled(coordinator.state.isRunning)

        Button("Stop") {
            coordinator.send(.stop)
        }
        .disabled(!coordinator.state.isRunning)

        Divider()

        Button("Import Notes…") {
            coordinator.send(.importNotes)
        }

        Button("Choose agy CLI…") {
            coordinator.send(.chooseCLI)
        }

        Button("Reset CLI Path") {
            coordinator.send(.resetCLI)
        }

        Divider()

        Button(coordinator.isPanelVisible ? "Hide Overlay  ⌃⌥⌘O" : "Show Overlay  ⌃⌥⌘O") {
            coordinator.send(.shortcut(.toggleOverlay))
        }

        Button(
            coordinator.canToggleAnswer
                ? (coordinator.isAnswerExpanded ? "Short Notes  ⌃⌥⌘A" : "Full Answer  ⌃⌥⌘A")
                : "No Full Answer"
        ) {
            coordinator.send(.shortcut(.toggleAnswer))
        }
        .disabled(!coordinator.canToggleAnswer)

        Button("Search Notes…  ⌃⌥⌘F") {
            coordinator.send(.shortcut(.openSearch))
        }

        if !coordinator.visibleCandidates.isEmpty {
            Menu("Candidates") {
                ForEach(Array(coordinator.visibleCandidates.enumerated()), id: \.element.id) { index, candidate in
                    let slot = index + 1
                    let isSelected = candidate.id == coordinator.activeCandidateID
                    Button {
                        coordinator.send(.shortcut(.selectCandidate(slot)))
                    } label: {
                        if isSelected {
                            Label("\(slot). \(candidate.title)  ⌃⌥⌘\(slot)", systemImage: "checkmark")
                        } else {
                            Text("\(slot). \(candidate.title)  ⌃⌥⌘\(slot)")
                        }
                    }
                }
            }
        }

        Divider()

        Button(coordinator.isTranscriptVisible ? "Hide Transcript Line" : "Show Transcript Line") {
            coordinator.toggleTranscriptVisibility()
        }

        Menu("Text Size") {
            Button("Smaller Text") {
                coordinator.decreaseTextSize()
            }
            .disabled(!coordinator.textSize.canDecrease)

            Button("Larger Text") {
                coordinator.increaseTextSize()
            }
            .disabled(!coordinator.textSize.canIncrease)

            Button("Reset Text Size") {
                coordinator.resetTextSize()
            }
            .disabled(coordinator.textSize == .small)

            Divider()

            Picker("Text Size", selection: textSizeBinding) {
                ForEach(OverlayTextSize.allCases) { size in
                    Text(size.menuTitle).tag(size)
                }
            }
            .pickerStyle(.inline)
        }

        if !coordinator.hotkeyErrors.isEmpty {
            Divider()

            Menu("Shortcut Status") {
                ForEach(Array(coordinator.hotkeyErrors.enumerated()), id: \.offset) { _, error in
                    Text(error.quietMessage)
                }
            }
        }

        Divider()

        Button("Quit InterviewNoteHelper") {
            NSApplication.shared.terminate(nil)
        }
    }
}
