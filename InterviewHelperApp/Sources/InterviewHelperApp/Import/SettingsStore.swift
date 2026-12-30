import Foundation

struct AppSettings: Sendable, Equatable {
    let isTranscriptVisible: Bool
    let textSize: OverlayTextSize
    let cliPath: String?

    init(
        isTranscriptVisible: Bool,
        textSize: OverlayTextSize,
        cliPath: String?
    ) {
        self.isTranscriptVisible = isTranscriptVisible
        self.textSize = textSize
        self.cliPath = cliPath
    }
}

@MainActor
protocol SettingsStore: AnyObject {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}

@MainActor
final class DefaultsSettingsStore: SettingsStore {
    static let transcriptVisibleKey = "isTranscriptVisible"
    static let textSizeKey = "textSize"
    static let cliPathKey = "cliPath"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> AppSettings {
        let isTranscriptVisible: Bool
        if let storedBool = defaults.object(forKey: Self.transcriptVisibleKey) as? Bool {
            isTranscriptVisible = storedBool
        } else {
            isTranscriptVisible = true
        }

        let textSize: OverlayTextSize
        if let rawSize = defaults.string(forKey: Self.textSizeKey),
           let parsedSize = OverlayTextSize(rawValue: rawSize) {
            textSize = parsedSize
        } else {
            textSize = .small
        }

        let cliPath: String?
        if let rawPath = defaults.string(forKey: Self.cliPathKey),
           let validated = Self.validatedCLIPath(rawPath) {
            cliPath = validated
        } else {
            if defaults.object(forKey: Self.cliPathKey) != nil {
                defaults.removeObject(forKey: Self.cliPathKey)
            }
            cliPath = nil
        }

        return AppSettings(
            isTranscriptVisible: isTranscriptVisible,
            textSize: textSize,
            cliPath: cliPath
        )
    }

    func save(_ settings: AppSettings) {
        defaults.set(settings.isTranscriptVisible, forKey: Self.transcriptVisibleKey)
        defaults.set(settings.textSize.rawValue, forKey: Self.textSizeKey)

        if let rawPath = settings.cliPath,
           let validated = Self.validatedCLIPath(rawPath) {
            defaults.set(validated, forKey: Self.cliPathKey)
        } else {
            defaults.removeObject(forKey: Self.cliPathKey)
        }
    }

    static func validatedCLIPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        guard trimmed.hasPrefix("/") else {
            return nil
        }
        guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
            return nil
        }
        return trimmed
    }
}
