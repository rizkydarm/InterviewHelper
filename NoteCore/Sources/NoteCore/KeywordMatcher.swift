import Foundation

public enum KeywordMatcher: Sendable, Equatable {
    public static func == (lhs: KeywordMatcher, rhs: KeywordMatcher) -> Bool {
        true
    }

    public static func rank(_ query: String, in notes: [Note], limit: Int) -> [RankedNote] {
        guard limit > 0, !notes.isEmpty else {
            return []
        }

        let queryChars = normalizeCharacters(query)
        guard !queryChars.isEmpty else {
            return []
        }
        let queryBigrams = bigrams(of: queryChars)

        var scored: [(index: Int, id: NoteID, score: Double)] = []
        scored.reserveCapacity(notes.count)

        for (index, note) in notes.enumerated() {
            let score = scoreNote(note, queryChars: queryChars, queryBigrams: queryBigrams)
            if score > 0.0 {
                scored.append((index: index, id: note.id, score: score))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.index < rhs.index
        }

        return scored.prefix(limit).map { RankedNote(id: $0.id, score: $0.score) }
    }

    // MARK: - Scoring Helpers

    private struct Bigram: Hashable {
        let first: Character
        let second: Character
    }

    private static func normalizeCharacters(_ text: String) -> [Character] {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let lowered = nfkc.lowercased()
        var chars: [Character] = []
        chars.reserveCapacity(lowered.count)
        for char in lowered where !char.isWhitespace {
            chars.append(char)
        }
        return chars
    }

    private static func bigrams(of chars: [Character]) -> Set<Bigram> {
        guard chars.count >= 2 else {
            return []
        }
        var set = Set<Bigram>()
        set.reserveCapacity(chars.count - 1)
        for index in 0..<(chars.count - 1) {
            set.insert(Bigram(first: chars[index], second: chars[index + 1]))
        }
        return set
    }

    private static func scoreNote(
        _ note: Note,
        queryChars: [Character],
        queryBigrams: Set<Bigram>
    ) -> Double {
        var best = 0.0

        for keyword in note.keywords {
            let raw = scoreField(keyword, queryChars: queryChars, queryBigrams: queryBigrams)
            let weighted = raw * 1.0
            if weighted > best {
                best = weighted
            }
        }

        if let question = note.question {
            let raw = scoreField(question, queryChars: queryChars, queryBigrams: queryBigrams)
            let weighted = raw * 0.9
            if weighted > best {
                best = weighted
            }
        }

        do {
            let raw = scoreField(note.title, queryChars: queryChars, queryBigrams: queryBigrams)
            let weighted = raw * 0.9
            if weighted > best {
                best = weighted
            }
        }

        for point in note.points {
            if let starter = point.starter {
                let raw = scoreField(starter, queryChars: queryChars, queryBigrams: queryBigrams)
                let weighted = raw * 0.5
                if weighted > best {
                    best = weighted
                }
            }
        }

        if let fullAnswer = note.fullAnswer {
            let raw = scoreField(fullAnswer, queryChars: queryChars, queryBigrams: queryBigrams)
            let weighted = raw * 0.5
            if weighted > best {
                best = weighted
            }
        }

        return best
    }

    private static func scoreField(
        _ field: String,
        queryChars: [Character],
        queryBigrams: Set<Bigram>
    ) -> Double {
        let fieldChars = normalizeCharacters(field)
        guard !fieldChars.isEmpty else {
            return 0.0
        }

        if containsSubsequence(fieldChars, queryChars) || containsSubsequence(queryChars, fieldChars) {
            return 1.0
        }

        let fieldBigrams = bigrams(of: fieldChars)
        let denominator = queryBigrams.count + fieldBigrams.count
        guard denominator > 0 else {
            return 0.0
        }

        let intersectionCount = queryBigrams.intersection(fieldBigrams).count
        return Double(2 * intersectionCount) / Double(denominator)
    }

    private static func containsSubsequence(_ haystack: [Character], _ needle: [Character]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else {
            return false
        }
        let lastStart = haystack.count - needle.count
        for start in 0...lastStart {
            var matched = true
            for offset in 0..<needle.count {
                if haystack[start + offset] != needle[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                return true
            }
        }
        return false
    }
}
