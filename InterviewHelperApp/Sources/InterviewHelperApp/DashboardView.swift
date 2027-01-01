import Foundation
import NoteCore
import SwiftUI

struct DashboardView: View {
    let coordinator: OverlayCoordinator

    private var state: OverlayState { coordinator.state }

    var body: some View {
        Form {
            Section("Interview Mode") {
                LabeledContent("Session", value: state.isRunning ? "Running" : "Stopped")
                if let status = state.audioStatus {
                    LabeledContent("Audio", value: status)
                }
                if let guidance = coordinator.audioRecoveryGuidance {
                    Text(guidance)
                        .foregroundStyle(.secondary)
                }
                if coordinator.permissionRecoveryURL != nil {
                    Button("Open System Settings…", action: coordinator.openPermissionSettings)
                }
                if state.isRunning {
                    Button("Stop Interview Mode") { coordinator.send(.stop) }
                } else {
                    Button("Start Interview Mode", action: coordinator.requestStartWithRecordingDisclosure)
                        .buttonStyle(.borderedProminent)
                }
            }

            Section("Notes") {
                LabeledContent("Notes loaded", value: state.noteCount.formatted())
                Button("Import Notes…") { coordinator.send(.importNotes) }
                if !state.importMessages.isEmpty {
                    DisclosureGroup("Import Details") {
                        ForEach(Array(state.importMessages.enumerated()), id: \.offset) { _, message in
                            Text(message)
                        }
                    }
                }
            }

            Section("Transcription") {
                Picker("Provider", selection: Binding(
                    get: { state.transcriptionProvider },
                    set: coordinator.setTranscriptionProvider
                )) {
                    ForEach(TranscriptionProviderKind.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                Text("Provider changes apply at the next session start.")
                    .foregroundStyle(.secondary)
                if let active = state.activeTranscriptionProvider {
                    LabeledContent("Active provider", value: active.displayName)
                }
                if let fallback = state.transcriptionFallbackReason {
                    Text(fallback)
                }
                if state.canRetryWithApple {
                    Button("Retry with Apple") { coordinator.send(.retryWithApple) }
                }

                LabeledContent("tinyASR model", value: state.tinyASRModelStatus ?? "Not downloaded")
                if let size = state.tinyASRDownloadSizeBytes {
                    LabeledContent("Download size", value: ByteCountFormatter.string(
                        fromByteCount: size, countStyle: .file
                    ))
                }
                if let progress = state.tinyASRDownloadProgress {
                    ProgressView("Downloading tinyASR", value: min(max(progress, 0), 1))
                }
                HStack {
                    Button("Download Model") { coordinator.send(.downloadTinyASRModel) }
                        .disabled(!state.tinyASRCanDownload)
                    Button("Delete Model", role: .destructive) { coordinator.send(.deleteTinyASRModel) }
                        .disabled(!state.tinyASRCanDelete || state.isRunning)
                }
            }

            Section("Settings") {
                Toggle("Show transcript line in overlay", isOn: Binding(
                    get: { state.isTranscriptVisible },
                    set: { coordinator.send(.setTranscriptVisible($0)) }
                ))
                Picker("Overlay text size", selection: Binding(
                    get: { state.textSize },
                    set: coordinator.setTextSize
                )) {
                    ForEach(OverlayTextSize.allCases) { size in
                        Text(size.menuTitle).tag(size)
                    }
                }
                if let status = state.acpStatus {
                    LabeledContent("agy CLI", value: status)
                }
                HStack {
                    Button("Choose agy CLI…") { coordinator.send(.chooseCLI) }
                    Button("Reset CLI Path") { coordinator.send(.resetCLI) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, minHeight: 400)
    }
}
