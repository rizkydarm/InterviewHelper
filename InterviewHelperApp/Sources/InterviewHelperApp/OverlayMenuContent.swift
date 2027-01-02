import AppKit
import NoteCore
import SwiftUI

struct OverlayMenuContent: View {
    let coordinator: OverlayCoordinator
    var agyConnection: AgyConnection? = nil
    var recheckAgy: () -> Void = {}
    let showDashboard: (OpenWindowAction) -> Void
    @Environment(\.openWindow) private var openWindow

    private var textSizeBinding: Binding<OverlayTextSize> {
        Binding(
            get: { coordinator.textSize },
            set: { newValue in
                coordinator.setTextSize(newValue)
            }
        )
    }

    private var transcriptionProviderBinding: Binding<TranscriptionProviderKind> {
        Binding(
            get: { coordinator.transcriptionProvider },
            set: { newValue in
                coordinator.setTranscriptionProvider(newValue)
            }
        )
    }

    var body: some View {
        Button("Show Dashboard") { showDashboard(openWindow) }

        Divider()

        Button("Start Interview Mode") {
            coordinator.requestStartWithRecordingDisclosure()
        }
        .disabled(coordinator.state.isRunning)

        Button("Stop") {
            coordinator.send(.stop)
        }
        .disabled(!coordinator.state.isRunning)

        Menu("Recording Scope") {
            Text(coordinator.recordingScopeExplanation)
        }

        Divider()

        Menu("Status") {
            Text(coordinator.state.isRunning ? "Session: Running" : "Session: Stopped")

            if let audioStatus = coordinator.audioStatus, !audioStatus.isEmpty {
                Text("Audio: \(audioStatus)")
            } else {
                Text(coordinator.state.isRunning ? "Audio: Checking…" : "Audio: Stopped")
            }

            if let recovery = coordinator.audioRecoveryGuidance {
                Text(recovery)
            }

            if coordinator.permissionRecoveryURL != nil {
                Button("Open System Settings…") {
                    coordinator.openPermissionSettings()
                }
            }

            if let acpStatus = coordinator.acpStatus, !acpStatus.isEmpty {
                Text("CLI: \(acpStatus)")
            }

            if coordinator.isNoHit {
                Text("Local Match: No matching note")
            }
        }

        if !coordinator.importMessages.isEmpty {
            Menu("Import Diagnostics (\(coordinator.importMessages.count))") {
                ForEach(Array(coordinator.importMessages.enumerated()), id: \.offset) { _, message in
                    Text(message)
                }
            }
        }

        Divider()

        Menu("Transcription") {
            Picker("Provider", selection: transcriptionProviderBinding) {
                ForEach(TranscriptionProviderKind.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }
            .pickerStyle(.inline)

            Text("Changes apply at next session start.")

            if let active = coordinator.activeTranscriptionProvider {
                Text("Active provider: \(active.displayName)")
            }
            if let reason = coordinator.transcriptionFallbackReason {
                Text(reason)
            }
            if coordinator.state.canRetryWithApple {
                Button("Retry with Apple") {
                    coordinator.send(.retryWithApple)
                }
            }

            Divider()

            if let sizeBytes = coordinator.tinyASRDownloadSizeBytes {
                Text("tinyASR model size: \(ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))")
            }

            if let progress = coordinator.tinyASRDownloadProgress {
                let pct = Int((min(max(progress, 0.0), 1.0) * 100.0).rounded())
                Text("tinyASR download: \(pct)%")
            }

            if let status = coordinator.tinyASRModelStatus, !status.isEmpty {
                Text("tinyASR status: \(status)")
            } else {
                Text("tinyASR status: Not downloaded")
            }

            Button("Download tinyASR Model") {
                coordinator.send(.downloadTinyASRModel)
            }
            .disabled(!coordinator.state.tinyASRCanDownload)

            Button("Delete tinyASR Model") {
                coordinator.send(.deleteTinyASRModel)
            }
            .disabled(!coordinator.tinyASRCanDelete || coordinator.state.isRunning)
        }

        Divider()

        Button("Import Notes…") {
            coordinator.send(.importNotes)
        }

        if let agyConnection {
            AgyConnectionLabel(state: agyConnection.state)
            Button("Recheck agy Connection", action: recheckAgy)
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
