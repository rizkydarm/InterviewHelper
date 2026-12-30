import AppKit
import SwiftUI

struct OverlayMenuContent: View {
    @Bindable var coordinator: OverlayCoordinator

    var body: some View {
        Button(coordinator.isPanelVisible ? "Hide Overlay" : "Show Overlay") {
            coordinator.toggleOverlay()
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

            Picker("Text Size", selection: $coordinator.textSize) {
                ForEach(OverlayTextSize.allCases) { size in
                    Text(size.menuTitle).tag(size)
                }
            }
            .pickerStyle(.inline)
        }

        Divider()

        Button("Quit InterviewNoteHelper") {
            NSApplication.shared.terminate(nil)
        }
    }
}
