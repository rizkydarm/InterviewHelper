import CoreGraphics
import Foundation

enum OverlayTextSize: String, CaseIterable, Identifiable, Sendable {
    case extraSmall
    case small
    case medium
    case large
    case extraLarge

    var id: String { rawValue }

    var basePointSize: CGFloat {
        switch self {
        case .extraSmall:
            return 10
        case .small:
            return 12
        case .medium:
            return 14
        case .large:
            return 16
        case .extraLarge:
            return 18
        }
    }

    var titlePointSize: CGFloat {
        basePointSize + 1.5
    }

    var transcriptPointSize: CGFloat {
        max(9, basePointSize - 1.5)
    }

    var keywordPointSize: CGFloat {
        basePointSize
    }

    var starterPointSize: CGFloat {
        basePointSize
    }

    var numberPointSize: CGFloat {
        max(9, basePointSize - 1)
    }

    var sourcePointSize: CGFloat {
        max(9, basePointSize - 2)
    }

    var lineSpacing: CGFloat {
        (basePointSize * 0.22).rounded()
    }

    var numberColumnWidth: CGFloat {
        (basePointSize * 1.35).rounded()
    }

    var panelWidth: CGFloat {
        switch self {
        case .extraSmall:
            return 320
        case .small:
            return 352
        case .medium:
            return 384
        case .large:
            return 416
        case .extraLarge:
            return 448
        }
    }

    var menuTitle: String {
        let points = Int(basePointSize)
        switch self {
        case .extraSmall:
            return "Extra Small (\(points) pt)"
        case .small:
            return "Small (\(points) pt)"
        case .medium:
            return "Medium (\(points) pt)"
        case .large:
            return "Large (\(points) pt)"
        case .extraLarge:
            return "Extra Large (\(points) pt)"
        }
    }

    var smaller: OverlayTextSize? {
        guard let index = Self.allCases.firstIndex(of: self), index > 0 else {
            return nil
        }
        return Self.allCases[index - 1]
    }

    var larger: OverlayTextSize? {
        guard let index = Self.allCases.firstIndex(of: self),
              index + 1 < Self.allCases.count else {
            return nil
        }
        return Self.allCases[index + 1]
    }

    var canDecrease: Bool {
        smaller != nil
    }

    var canIncrease: Bool {
        larger != nil
    }
}
