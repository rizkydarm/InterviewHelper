import Foundation

/// Persisted user preference for local Japanese transcription.
/// Apple remains the default, including for existing installations.
public enum TranscriptionProviderKind: String, Sendable, Equatable, Hashable, CaseIterable, Codable, Identifiable {
    case apple
    case tinyASR = "tinyasr"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .apple:
            return "Apple"
        case .tinyASR:
            return "tinyASR (Japanese, experimental)"
        }
    }

    /// Speech recognition OS permission is only required for Apple SpeechAnalyzer/SpeechTranscriber.
    /// System audio permission is required for either provider.
    public var requiresSpeechPermission: Bool {
        switch self {
        case .apple:
            return true
        case .tinyASR:
            return false
        }
    }
}

/// Local readiness outcome reported before creating a transcription session.
public enum TranscriptionProviderReadiness: Sendable, Equatable {
    case ready
    case systemAudioPermissionDenied
    case speechPermissionDenied
    case unsupportedLocale
    case assetsMissing
    case assetsInvalid(reason: String)
    case initializationFailed(reason: String)

    public var isReady: Bool {
        if case .ready = self {
            return true
        }
        return false
    }

    public var summary: String {
        switch self {
        case .ready:
            return "Ready"
        case .systemAudioPermissionDenied:
            return "System audio permission denied"
        case .speechPermissionDenied:
            return "Speech recognition permission denied"
        case .unsupportedLocale:
            return "Japanese (ja-JP) is not supported on this Mac"
        case .assetsMissing:
            return "Model assets are not downloaded"
        case .assetsInvalid(let reason):
            return "Model assets are invalid: \(reason)"
        case .initializationFailed(let reason):
            return "Provider failed to initialize: \(reason)"
        }
    }
}

/// Startup selection decision enforcing the Phase 2 fallback and preference rules.
public enum TranscriptionStartResolution: Sendable, Equatable {
    /// Start transcription with `activeProvider`.
    /// When `isFallback` is true, `preferredProvider` is preserved in settings and `reason` explains why.
    case useProvider(
        activeProvider: TranscriptionProviderKind,
        preferredProvider: TranscriptionProviderKind,
        isFallback: Bool,
        reason: String?
    )

    /// System audio permission is denied; blocks both providers.
    case blockedSystemAudio(
        preferredProvider: TranscriptionProviderKind,
        reason: String
    )

    /// No provider is ready; keep manual search available and offer setup or retry.
    case manualOnly(
        preferredProvider: TranscriptionProviderKind,
        reason: String
    )
}

/// Recovery guidance produced when an active transcription session fails mid-session.
public struct TranscriptionFailureOutcome: Sendable, Equatable {
    public let preferredProvider: TranscriptionProviderKind
    public let failedProvider: TranscriptionProviderKind
    public let shouldEndGeneration: Bool
    public let shouldClearPreview: Bool
    public let manualSearchAvailable: Bool
    public let offersAppleRetry: Bool
    public let reason: String

    public init(
        preferredProvider: TranscriptionProviderKind,
        failedProvider: TranscriptionProviderKind,
        shouldEndGeneration: Bool,
        shouldClearPreview: Bool,
        manualSearchAvailable: Bool,
        offersAppleRetry: Bool,
        reason: String
    ) {
        self.preferredProvider = preferredProvider
        self.failedProvider = failedProvider
        self.shouldEndGeneration = shouldEndGeneration
        self.shouldClearPreview = shouldClearPreview
        self.manualSearchAvailable = manualSearchAvailable
        self.offersAppleRetry = offersAppleRetry
        self.reason = reason
    }
}

/// Pure fallback policy matching docs/PHASE2-TINYASR-PLAN.md.
public enum TranscriptionFallbackPolicy {
    /// Resolves which provider to use for a session start without mutating the user's preference.
    public static func resolveStart(
        preferred: TranscriptionProviderKind,
        systemAudioPermissionGranted: Bool,
        appleReadiness: TranscriptionProviderReadiness,
        tinyASRReadiness: TranscriptionProviderReadiness
    ) -> TranscriptionStartResolution {
        guard systemAudioPermissionGranted else {
            return .blockedSystemAudio(
                preferredProvider: preferred,
                reason: "System audio permission denied. Enable Screen & System Audio Recording in System Settings; both providers are blocked until access is granted."
            )
        }

        switch preferred {
        case .apple:
            if appleReadiness.isReady {
                return .useProvider(
                    activeProvider: .apple,
                    preferredProvider: .apple,
                    isFallback: false,
                    reason: nil
                )
            }
            return .manualOnly(
                preferredProvider: .apple,
                reason: "Apple transcription unavailable (\(appleReadiness.summary)). Preference kept as Apple; manual search remains available."
            )

        case .tinyASR:
            if tinyASRReadiness.isReady {
                return .useProvider(
                    activeProvider: .tinyASR,
                    preferredProvider: .tinyASR,
                    isFallback: false,
                    reason: nil
                )
            }
            if appleReadiness.isReady {
                return .useProvider(
                    activeProvider: .apple,
                    preferredProvider: .tinyASR,
                    isFallback: true,
                    reason: "tinyASR unavailable (\(tinyASRReadiness.summary)). Using Apple for this session only; preference remains tinyASR."
                )
            }
            return .manualOnly(
                preferredProvider: .tinyASR,
                reason: "tinyASR unavailable (\(tinyASRReadiness.summary)) and Apple is not ready (\(appleReadiness.summary)). Manual search remains available; complete setup or retry in Settings."
            )
        }
    }

    /// Resolves mid-session provider error, capture failure, or stream discontinuity.
    /// Ends the current generation, clears preview, keeps manual search available immediately,
    /// and leaves the user's provider preference unchanged.
    public static func resolveRuntimeFailure(
        preferred: TranscriptionProviderKind,
        active: TranscriptionProviderKind,
        reason: String
    ) -> TranscriptionFailureOutcome {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = trimmed.isEmpty ? "\(active.displayName) stopped unexpectedly." : trimmed
        return TranscriptionFailureOutcome(
            preferredProvider: preferred,
            failedProvider: active,
            shouldEndGeneration: true,
            shouldClearPreview: true,
            manualSearchAvailable: true,
            offersAppleRetry: active == .tinyASR,
            reason: message
        )
    }
}
