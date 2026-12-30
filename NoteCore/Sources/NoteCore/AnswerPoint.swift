import Foundation

public struct AnswerPoint: Sendable, Equatable {
    public let keyword: String?
    public let starter: String?

    public init(keyword: String?, starter: String?) {
        self.keyword = keyword
        self.starter = starter
    }
}
