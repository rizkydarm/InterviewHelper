import Foundation
import NoteCore

enum AudioPermission: Sendable, Equatable {
    case systemAudio
    case screenCaptureFallback
    case speech
}

enum AudioFailure: Error, Sendable, Equatable {
    case denied(AudioPermission)
    case unsupportedLocale
    case assets
    case capture
    case conversion
    case discontinuity
    case analysis
}

enum AudioStatus: Sendable, Equatable {
    case stopped
    case checking
    case needsPermission(AudioPermission)
    case needsAssets
    case downloading(fraction: Double?)
    case listening
    case listeningWithCoreAudio
    case listeningWithScreenCaptureFallback
    case failed(AudioFailure)
}

enum AudioEvent: Sendable, Equatable {
    case status(AudioStatus)
    case providerSelected(STTProviderID, fallbackReason: String?)
    case providerUnavailable(reason: String)
    case playbackQuiet(Bool)
    case volatile(TranscriptSegment)
    case final(TranscriptSegment)
    case questionEnd(DetectedQuestion)
}

protocol InterviewAudioService: Actor {
    func start(generation: UInt64) -> AsyncStream<AudioEvent>
    func start(generation: UInt64, provider: TranscriptionProviderKind) -> AsyncStream<AudioEvent>
    func stop(generation: UInt64) async
}

extension InterviewAudioService {
    func start(generation: UInt64, provider: TranscriptionProviderKind) -> AsyncStream<AudioEvent> {
        start(generation: generation)
    }
}

// MARK: - Actionable Permission & Status Guidance

extension AudioPermission {
    /// Explanation presented before requesting OS access so the user knows only system playback
    /// is read and no microphone input or recordings are used.
    var prePromptExplanation: String {
        switch self {
        case .systemAudio:
            return "Allow System Audio Recording to transcribe playback from Zoom and other apps on this Mac. The app never uses your microphone, reads screen frames, or saves audio. Transcription stays on this Mac."
        case .screenCaptureFallback:
            return "This Mac cannot start Core Audio playback capture. ScreenCaptureKit may ask for broader Screen Recording access. InterviewNoteHelper reads only playback audio, processes it locally, and saves no audio or screen frames."
        case .speech:
            return "InterviewNoteHelper needs local Speech Recognition access to transcribe Japanese interview audio on-device."
        }
    }

    /// Deep link to the matching macOS System Settings privacy pane for denial/revocation recovery.
    var settingsURL: URL? {
        switch self {
        case .systemAudio:
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AudioCapture")
        case .screenCaptureFallback:
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")
        case .speech:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        }
    }

    /// Actionable recovery instructions when permission is denied or revoked.
    var denialRecoveryGuidance: String {
        switch self {
        case .systemAudio:
            return "Enable InterviewNoteHelper under System Audio Recording Only in System Settings > Privacy & Security > Screen & System Audio Recording, then quit and relaunch the app if macOS requests a restart. Manual search remains available."
        case .screenCaptureFallback:
            return "To use the ScreenCaptureKit fallback, allow InterviewNoteHelper under Screen & System Audio Recording in System Settings. Manual search remains available."
        case .speech:
            return "Enable InterviewNoteHelper in System Settings > Privacy & Security > Speech Recognition, then retry Interview Mode. Manual search remains available."
        }
    }
}

extension AudioFailure {
    var allowsAppleRetry: Bool {
        switch self {
        case .analysis, .assets, .unsupportedLocale, .denied(.speech):
            return true
        case .capture, .conversion, .discontinuity, .denied(.systemAudio), .denied(.screenCaptureFallback):
            return false
        }
    }

    var recoveryGuidance: String {
        switch self {
        case .denied(let permission):
            return permission.denialRecoveryGuidance
        case .unsupportedLocale:
            return "On-device Japanese (ja-JP) speech transcription is not supported on this Mac. Manual search remains available."
        case .assets:
            return "Japanese speech model download failed. Check network connectivity and retry Start Interview Mode. Manual search remains available."
        case .capture:
            return "System audio capture stopped unexpectedly. Verify playback and System Audio Recording access, then retry Start Interview Mode. Relaunch if the problem persists."
        case .conversion:
            return "Captured system audio format could not be converted for local transcription. Retry Start Interview Mode."
        case .discontinuity:
            return "Audio stream discontinuity or buffer overflow occurred. Retry Start Interview Mode."
        case .analysis:
            return "On-device speech analysis stopped unexpectedly. Retry Start Interview Mode."
        }
    }
}

extension AudioStatus {
    var userFacingSummary: String {
        switch self {
        case .stopped:
            return "Audio stopped"
        case .checking:
            return "Checking audio & speech readiness…"
        case .needsPermission(.systemAudio):
            return "System audio access needed (no microphone)"
        case .needsPermission(.screenCaptureFallback):
            return "Starting ScreenCaptureKit fallback (Screen Recording access may be needed)"
        case .needsPermission(.speech):
            return "Local speech access needed"
        case .needsAssets:
            return "Japanese speech model required"
        case .downloading(let fraction):
            if let fraction {
                let percent = Int((min(max(fraction, 0.0), 1.0) * 100.0).rounded())
                return "Downloading Japanese speech model (\(percent)%)"
            }
            return "Downloading Japanese speech model…"
        case .listening:
            return "Listening to system audio (ja-JP)"
        case .listeningWithCoreAudio:
            return "Listening to system audio via Core Audio (ja-JP)"
        case .listeningWithScreenCaptureFallback:
            return "Listening to system audio via ScreenCaptureKit fallback (ja-JP)"
        case .failed(.denied(.screenCaptureFallback)):
            return "ScreenCaptureKit fallback permission denied — open System Settings"
        case .failed(.denied(.systemAudio)):
            return "System audio permission denied — open System Settings and relaunch"
        case .failed(.denied(.speech)):
            return "Speech recognition permission denied — open System Settings"
        case .failed(.unsupportedLocale):
            return "On-device Japanese speech unavailable on this Mac"
        case .failed(.assets):
            return "Japanese speech model unavailable — retry"
        case .failed(.capture):
            return "System audio capture interrupted — retry"
        case .failed(.conversion):
            return "Audio conversion error — retry"
        case .failed(.discontinuity):
            return "Audio stream reset needed — retry"
        case .failed(.analysis):
            return "Speech analysis error — retry"
        }
    }

    var recoveryGuidance: String? {
        switch self {
        case .needsPermission(let permission):
            return permission.prePromptExplanation
        case .needsAssets:
            return "Downloading the on-device Japanese (ja-JP) speech model requires network access once; transcription runs locally afterward."
        case .failed(let failure):
            return failure.recoveryGuidance
        case .stopped, .checking, .downloading, .listening, .listeningWithCoreAudio, .listeningWithScreenCaptureFallback:
            return nil
        }
    }
}
