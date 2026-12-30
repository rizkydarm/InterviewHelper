import Foundation

enum DisplaySource: String, Sendable, Equatable {
    case fixture
    case agy
    case local
    case manual

    var quietLabel: String? {
        switch self {
        case .fixture:
            return "Sample"
        case .agy:
            return nil
        case .local:
            return "Local"
        case .manual:
            return "Manual"
        }
    }
}
