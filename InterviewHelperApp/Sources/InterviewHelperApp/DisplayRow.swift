import Foundation

struct DisplayRow: Sendable, Equatable, Identifiable {
    let number: Int
    let keyword: String?
    let starter: String?

    var id: Int { number }
}
