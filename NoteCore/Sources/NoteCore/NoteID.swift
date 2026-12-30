import Foundation

public struct NoteID: Hashable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        let utf8 = rawValue.utf8
        guard utf8.count >= 4, utf8.first == UInt8(ascii: "n") else {
            return nil
        }

        let digits = utf8.dropFirst()
        for byte in digits {
            guard byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") else {
                return nil
            }
        }

        if digits.count > 3 && digits.first == UInt8(ascii: "0") {
            return nil
        }

        let digitString = String(rawValue.dropFirst())
        guard let ordinal = Int(digitString), ordinal >= 1 else {
            return nil
        }

        self.rawValue = rawValue
    }

    internal init(ordinal: Int) {
        precondition(ordinal >= 1, "NoteID ordinal must be at least 1.")
        if ordinal < 10 {
            self.rawValue = "n00\(ordinal)"
        } else if ordinal < 100 {
            self.rawValue = "n0\(ordinal)"
        } else {
            self.rawValue = "n\(ordinal)"
        }
    }
}
